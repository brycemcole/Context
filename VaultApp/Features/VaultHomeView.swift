import PhotosUI
import Photos
import QuickLook
import QuickLookThumbnailing
import CoreTransferable
import SafariServices
import SwiftUI
import UIKit
import UIKit.UIGestureRecognizerSubclass
import UniformTypeIdentifiers
import AVKit

private enum StorageViewMode: String, Equatable {
    case grid
    case list
}

enum StorageSortOrder: String, Equatable, Sendable {
    case newest
    case oldest
    case recentlyOpened
    case name
    case size
}

struct VaultLibraryQueryResult: Sendable {
    let entries: [VaultEntry]
    let orderedEntries: [VaultEntry]
    let dashboard: [AllDashboardItem]
    let groups: [StorageEntryGroup]
    var sourceGroups: [SocialSourceGroup] = []
}

struct VaultLibraryQuerySnapshot: Sendable {
    let manifest: VaultManifest
    let foldersByID: [UUID: VaultFolder]
    let activeEntriesByFolderID: [UUID: [VaultEntry]]
    let childFolderIDsByParent: [UUID: [UUID]]
    let visibleFolderIDs: Set<UUID>
    var hiddenFolderIDs: Set<UUID> = []
    var lockedFolderIDs: Set<UUID> = []
    let searchDocuments: [UUID: VaultSearchDocument]
    let searchReuseKeys: [UUID: VaultSearchReuseKey]
    static let semanticWeight = 15.0

    func build(folderID: UUID?, favorites: Bool, mediaFilter: StorageMediaFilter,
               sortOrder: StorageSortOrder, search: String, grouping: StorageGrouping = .none,
               source: SocialSourceSelection? = nil,
               semanticScores: [UUID: Float] = [:]) -> VaultLibraryQueryResult {
        let query = VaultSearchQuery.parse(search)
        var semanticFilterQuery = query
        semanticFilterQuery.terms = query.terms.filter(\.isNegated)
        let isSearching = !search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let folders = (manifest.folders ?? []).filter { $0.deletedAt == nil }
        let coverIDs = Set(folders.compactMap(\.coverEntryID))
        let candidates: [VaultEntry]
        var favoriteScope: Set<UUID>?
        var browseScope: [UUID] = []
        if favorites, !isSearching, let folderID {
            guard foldersByID[folderID] != nil else {
                return VaultLibraryQueryResult(entries: [], orderedEntries: [], dashboard: [], groups: [])
            }
            let scope = VaultFolderDisplayEntries.favoriteScopeFolderIDs(
                for: folderID,
                childFolderIDsByParent: childFolderIDsByParent,
                aggregateVisibleFolderIDs: visibleFolderIDs)
            favoriteScope = scope
            candidates = scope.flatMap { activeEntriesByFolderID[$0, default: []] }
        } else if !favorites, let folderID {
            // A selected folder that is not in the index — it was just deleted,
            // or the snapshot is mid-rebuild — must not fall back to the whole
            // manifest. The folder branch below applies no visibility filter
            // because its candidates are already scoped to one folder, so
            // widening it here would list hidden and locked folders' items.
            guard foldersByID[folderID] != nil else {
                return VaultLibraryQueryResult(entries: [], orderedEntries: [], dashboard: [], groups: [])
            }
            browseScope = VaultFolderDisplayEntries.scopeFolderIDs(
                for: folderID,
                childFolderIDsByParent: childFolderIDsByParent,
                hiddenFolderIDs: hiddenFolderIDs,
                lockedFolderIDs: lockedFolderIDs)
            candidates = VaultFolderDisplayEntries.entries(
                inScope: browseScope,
                activeEntriesByFolderID: activeEntriesByFolderID)
        } else {
            candidates = manifest.entries
        }
        let browseScopeSet = Set(browseScope)
        var entries: [VaultEntry] = []
        var scores: [UUID: Double] = [:]
        for (offset, entry) in candidates.enumerated() {
            if offset.isMultiple(of: 64), Task.isCancelled { break }
            guard entry.deletedAt == nil, mediaFilter.matches(entry) else { continue }
            let visible = entry.folderID.map(visibleFolderIDs.contains) ?? true
            if isSearching {
                guard visible || entry.folderID.map(browseScopeSet.contains) == true,
                      !entry.ephemeralDuplicate else { continue }
                let document: VaultSearchDocument
                var names: [String] = []
                var cursor = entry.folderID
                var visited: Set<UUID> = []
                while let id = cursor, visited.insert(id).inserted, let folder = foldersByID[id] {
                    names.append(folder.name)
                    cursor = folder.parentID
                }
                let folderPath = names.reversed().joined(separator: " ")
                let reuseKey = VaultSearchReuseKey(entry: entry, folderPath: folderPath)
                if searchReuseKeys[entry.id] == reuseKey, let cached = searchDocuments[entry.id] {
                    document = cached
                } else {
                    document = VaultSearchDocument.make(entry: entry, folderPath: folderPath)
                }
                let semantic = semanticScores[entry.id].map(Double.init)
                if let match = VaultSearchEngine.match(document: document, query: query) {
                    scores[entry.id] = match.score + (semantic ?? 0) * Self.semanticWeight
                } else if let semantic, VaultSearchEngine.match(document: document, query: semanticFilterQuery) != nil {
                    scores[entry.id] = semantic * Self.semanticWeight
                } else {
                    continue
                }
            } else if favorites {
                if let favoriteScope {
                    guard entry.favorite, !entry.ephemeralDuplicate,
                          entry.folderID.map(favoriteScope.contains) == true else { continue }
                } else {
                    guard entry.favorite, visible else { continue }
                }
            } else if let folderID {
                // Opening a folder shows what is inside it and its unlocked
                // subfolders; candidates are already limited to that scope.
                guard entry.folderID.map(browseScopeSet.contains) == true else { continue }
            } else {
                guard visible, !coverIDs.contains(entry.id) else { continue }
                if let id = entry.folderID, let folder = foldersByID[id] {
                    if folder.name == "Input" { continue }
                    if entry.kind == .comic, let parent = folder.parentID,
                       foldersByID[parent]?.name.caseInsensitiveCompare("Manga") == .orderedSame { continue }
                }
            }
            entries.append(entry)
        }
        var sourceGroups: [SocialSourceGroup] = []
        if folderID != nil, !favorites, !isSearching {
            var sources: [UUID: SocialPostSource] = [:]
            for (offset, entry) in entries.enumerated() {
                if offset.isMultiple(of: 64), Task.isCancelled { break }
                if let value = SocialPostSource(entry: entry) { sources[entry.id] = value }
            }
            sourceGroups = SocialSourceGroup.make(from: Array(sources.values))
            if let source, sourceGroups.contains(where: { $0.platform == source.platform }) {
                entries.removeAll { entry in
                    guard let value = sources[entry.id], value.platform == source.platform else { return true }
                    return source.accountKey.map { $0 != value.accountKey } ?? false
                }
            }
        }
        let comics = !entries.isEmpty && entries.allSatisfy { $0.kind == .comic }
        entries.sort { lhs, rhs in
            if isSearching {
                let left = scores[lhs.id, default: 0], right = scores[rhs.id, default: 0]
                if left != right { return left > right }
                if lhs.importedAt != rhs.importedAt { return lhs.importedAt > rhs.importedAt }
            } else if comics {
                let left = lhs.bookChapter ?? lhs.bookVolume ?? .greatestFiniteMagnitude
                let right = rhs.bookChapter ?? rhs.bookVolume ?? .greatestFiniteMagnitude
                if left != right { return left < right }
                let comparison = lhs.originalName.localizedStandardCompare(rhs.originalName)
                if comparison != .orderedSame { return comparison == .orderedAscending }
            } else {
                switch sortOrder {
                case .newest: if lhs.importedAt != rhs.importedAt { return lhs.importedAt > rhs.importedAt }
                case .oldest: if lhs.importedAt != rhs.importedAt { return lhs.importedAt < rhs.importedAt }
                case .recentlyOpened: if lhs.lastAccessDate != rhs.lastAccessDate { return lhs.lastAccessDate > rhs.lastAccessDate }
                case .name:
                    let comparison = lhs.originalName.localizedStandardCompare(rhs.originalName)
                    if comparison != .orderedSame { return comparison == .orderedAscending }
                case .size: if lhs.plainByteCount != rhs.plainByteCount { return lhs.plainByteCount > rhs.plainByteCount }
                }
            }
            return lhs.id.uuidString < rhs.id.uuidString
        }
        var dashboard = entries.map(AllDashboardItem.entry)
        if !isSearching, !favorites, folderID == nil, mediaFilter == .all || mediaFilter == .documents,
           let root = folders.first(where: { $0.parentID == nil && $0.name.caseInsensitiveCompare("Manga") == .orderedSame }) {
            dashboard += folders.filter { $0.parentID == root.id && visibleFolderIDs.contains($0.id) }.map(AllDashboardItem.manga)
            let bytes = activeEntriesByFolderID.mapValues { $0.reduce(Int64(0)) { $0 + $1.plainByteCount } }
            let lastOpened = activeEntriesByFolderID.compactMapValues { $0.map { max($0.lastReadAt ?? .distantPast, $0.lastAccessDate) }.max() }
            dashboard.sort { lhs, rhs in
                func values(_ item: AllDashboardItem) -> (Date, String, Int64) {
                    switch item {
                    case .entry(let entry): (sortOrder == .recentlyOpened ? entry.lastAccessDate : entry.importedAt, entry.originalName, entry.plainByteCount)
                    case .manga(let folder):
                        (sortOrder == .recentlyOpened ? lastOpened[folder.id] ?? folder.createdAt : folder.createdAt,
                         folder.name, bytes[folder.id, default: 0])
                    }
                }
                let left = values(lhs), right = values(rhs)
                switch sortOrder {
                case .newest: if left.0 != right.0 { return left.0 > right.0 }
                case .oldest: if left.0 != right.0 { return left.0 < right.0 }
                case .recentlyOpened: if left.0 != right.0 { return left.0 > right.0 }
                case .name:
                    let comparison = left.1.localizedStandardCompare(right.1)
                    if comparison != .orderedSame { return comparison == .orderedAscending }
                case .size: if left.2 != right.2 { return left.2 > right.2 }
                }
                return lhs.id < rhs.id
            }
        }
        var effectiveGrouping = grouping
        if grouping == .none, !favorites, folderID != nil,
           Set(entries.lazy.compactMap(\.folderID)).count > 1 {
            effectiveGrouping = .folder
        }
        let groups = effectiveGrouping == .folder
            ? makeFolderGroups(entries, baseFolderID: folderID, scopeOrder: isSearching ? [] : browseScope)
            : makeGroups(entries, grouping: effectiveGrouping)
        return VaultLibraryQueryResult(entries: entries, orderedEntries: entries, dashboard: dashboard,
                                       groups: groups, sourceGroups: sourceGroups)
    }

    /// Sections named after the subfolder an item lives in, relative to the
    /// folder being browsed. Items directly in that folder use its own name.
    private func makeFolderGroups(_ entries: [VaultEntry], baseFolderID: UUID?, scopeOrder: [UUID]) -> [StorageEntryGroup] {
        var titles: [UUID: String] = [:]
        func title(for id: UUID) -> String {
            if let cached = titles[id] { return cached }
            var names: [String] = []
            var cursor: UUID? = id
            var visited: Set<UUID> = []
            while let current = cursor, visited.insert(current).inserted, let folder = foldersByID[current] {
                if current == baseFolderID, !names.isEmpty { break }
                names.append(folder.name)
                cursor = folder.parentID
            }
            let value = names.reversed().joined(separator: " › ")
            titles[id] = value
            return value
        }
        var values: [UUID: [VaultEntry]] = [:]
        var appearance: [UUID] = []
        for entry in entries {
            guard let id = entry.folderID else { continue }
            if values[id] == nil { appearance.append(id) }
            values[id, default: []].append(entry)
        }
        let order = scopeOrder.isEmpty ? appearance : scopeOrder.filter { values[$0] != nil }
        return order.map { StorageEntryGroup(id: $0.uuidString, title: title(for: $0), entries: values[$0] ?? []) }
    }

    private func makeGroups(_ entries: [VaultEntry], grouping: StorageGrouping) -> [StorageEntryGroup] {
        guard grouping != .none else { return [] }
        var order: [String] = []
        var titles: [String: String] = [:]
        var values: [String: [VaultEntry]] = [:]
        for entry in entries {
            let group = groupIdentity(for: entry, grouping: grouping)
            if values[group.id] == nil { order.append(group.id); titles[group.id] = group.title }
            values[group.id, default: []].append(entry)
        }
        return order.map { StorageEntryGroup(id: $0, title: titles[$0] ?? $0, entries: values[$0] ?? []) }
    }

    private func groupIdentity(for entry: VaultEntry, grouping: StorageGrouping) -> (id: String, title: String) {
        switch grouping {
        case .none, .folder:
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
            case .wallet: return ("wallets", "Wallets")
            case .note: return ("notes", "Notes")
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
}

private struct FilterSnapshotKey: Hashable {
    let libraryRevision: Int
    let searchRevision: Int
    var semanticRevision = 0
    let visibilityRevision: Int
    let sortOrder: String
    let grouping: String
    let folderID: UUID?
    let favorites: Bool
    let mediaFilter: String
    let searchQuery: String
    var socialSource: String = ""
}

private struct SelectionScopeKey: Equatable {
    let folderID: UUID?
    let favorites: Bool
    let mediaFilter: String
    let searchQuery: String
    let viewingTrash: Bool
    let trashFolderID: UUID?
}

private extension UTType {
    static let vaultEntryBatch = UTType(exportedAs: "com.bryce.vault.entry-batch")
}

/// Measured height of a single folder pill, used to keep the horizontal pill
/// rows at their content height instead of expanding into the navigation bar's
/// hit-testing band.
private struct FolderPillHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0

    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

private struct VaultCellVisibility: ViewModifier {
    @Binding var isVisible: Bool

    // Geometry is re-evaluated whenever a cell reappears. Scroll-visibility
    // callbacks are not, so a cell hidden by a cover, lock, or background
    // transition could stay "off screen" and never load its thumbnail.
    func body(content: Content) -> some View {
        content.onGeometryChange(for: Bool.self, of: { proxy in
            // bounds(of:) is expressed in this view's local space, so compare
            // it against the local rect rather than the scroll-space frame.
            guard let viewport = proxy.bounds(of: .scrollView) else { return true }
            return CGRect(origin: .zero, size: proxy.size).intersects(viewport.insetBy(dx: 0, dy: -120))
        }) { next in
            if isVisible != next { isVisible = next }
        }
    }
}

private extension View {
    func vaultTrackOnScreen(_ isVisible: Binding<Bool>) -> some View {
        modifier(VaultCellVisibility(isVisible: isVisible))
    }
}

struct VaultSelectionRange {
    let order: [UUID]
    let anchor: UUID
    let original: Set<UUID>

    func selection(through endpoint: UUID) -> Set<UUID> {
        guard let start = order.firstIndex(of: anchor), let end = order.firstIndex(of: endpoint) else { return original }
        let range = Set(order[min(start, end)...max(start, end)])
        return original.contains(anchor) ? original.subtracting(range) : original.union(range)
    }
}

private struct VaultSelectionMarker: UIViewRepresentable {
    let id: UUID

    final class Marker: UIView {
        var entryID: UUID?
    }

    func makeUIView(context: Context) -> Marker {
        let view = Marker()
        view.isUserInteractionEnabled = false
        view.entryID = id
        return view
    }

    func updateUIView(_ view: Marker, context: Context) { view.entryID = id }
}

private struct VaultRangeSelectionGesture: UIViewRepresentable {
    let enabled: Bool
    let begin: (UUID) -> Bool
    let change: (UUID) -> Void
    let end: () -> Void

    final class Host: UIView {
        let recognizer = Recognizer()

        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard window != nil else {
                recognizer.view?.removeGestureRecognizer(recognizer)
                return
            }
            var ancestor = superview
            while let view = ancestor {
                if let scroll = view as? UIScrollView {
                    if recognizer.view !== scroll { scroll.addGestureRecognizer(recognizer) }
                    break
                }
                ancestor = view.superview
            }
        }
    }

    final class Recognizer: UIGestureRecognizer {
        var beginSelection: ((UUID) -> Bool)?
        var changeSelection: ((UUID) -> Void)?
        var endSelection: (() -> Void)?
        private var anchorTouch: UITouch?
        private var scrollTouch: UITouch?
        private var startPoint = CGPoint.zero
        private var scrollPoint = CGPoint.zero
        private var scrubbing = false
        private var hold: Timer?
        private var displayLink: CADisplayLink?
        private var lastID: UUID?
        private var selecting = false

        private func entry(at point: CGPoint, in root: UIView) -> UUID? {
            if let marker = root as? VaultSelectionMarker.Marker,
               marker.bounds.contains(marker.convert(point, from: view)) { return marker.entryID }
            for child in root.subviews where !child.isHidden && child.alpha > 0 {
                if let id = entry(at: point, in: child) { return id }
            }
            return nil
        }

        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
            if anchorTouch == nil, let view {
                let candidates = touches
                    .filter { entry(at: $0.location(in: view), in: view) != nil }
                    .sorted { $0.location(in: view).x < $1.location(in: view).x }
                guard let touch = candidates.first else { state = .failed; return }
                anchorTouch = touch
                startPoint = touch.location(in: view)
                hold = Timer.scheduledTimer(timeInterval: 0.3, target: self, selector: #selector(activate), userInfo: nil, repeats: false)
            } else if selecting, scrollTouch == nil, let touch = touches.first {
                beginScrolling(with: touch)
            } else if !selecting {
                state = .failed
            }
        }

        private func beginScrolling(with touch: UITouch) {
            scrollTouch = touch
            scrollPoint = touch.location(in: view?.window)
            if let scroll = view as? UIScrollView {
                let frame = scroll.convert(scroll.bounds, to: scroll.window)
                scrubbing = scrollPoint.x >= frame.maxX - 44
            }
        }

        @objc private func activate() {
            guard state == .possible, let view, let touch = anchorTouch,
                  let id = entry(at: touch.location(in: view), in: view), beginSelection?(id) == true else {
                state = .failed
                return
            }
            selecting = true
            lastID = id
            state = .began
            displayLink = CADisplayLink(target: self, selector: #selector(updateSelection))
            displayLink?.add(to: .main, forMode: .common)
            (view as? UIScrollView)?.flashScrollIndicators()
        }

        override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
            guard let touch = anchorTouch, let view else { return }
            if !selecting {
                let point = touch.location(in: view)
                if hypot(point.x - startPoint.x, point.y - startPoint.y) > 10 { state = .failed }
                return
            }
            if scrollTouch == nil, let touch = touches.first(where: { $0 !== anchorTouch }) {
                beginScrolling(with: touch)
            }
            if let scrollTouch, touches.contains(scrollTouch), let scroll = view as? UIScrollView {
                let point = scrollTouch.location(in: scroll.window)
                let minimum = -scroll.adjustedContentInset.top
                let maximum = max(minimum, scroll.contentSize.height - scroll.bounds.height + scroll.adjustedContentInset.bottom)
                let track = max(1, scroll.bounds.height - scroll.adjustedContentInset.top - scroll.adjustedContentInset.bottom)
                let delta = scrubbing ? (point.y - scrollPoint.y) * (maximum - minimum) / track : scrollPoint.y - point.y
                let y = min(maximum, max(minimum, scroll.contentOffset.y + delta))
                scroll.setContentOffset(CGPoint(x: scroll.contentOffset.x, y: y), animated: false)
                scrollPoint = point
            }
            state = .changed
            updateSelection()
        }

        @objc private func updateSelection() {
            guard selecting, let view, let touch = anchorTouch,
                  let id = entry(at: touch.location(in: view), in: view), id != lastID else { return }
            lastID = id
            changeSelection?(id)
        }

        override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
            if let anchorTouch, touches.contains(anchorTouch) {
                state = selecting ? .ended : .failed
                finish()
            } else if let scrollTouch, touches.contains(scrollTouch) {
                self.scrollTouch = nil
                scrubbing = false
            }
        }

        override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
            state = selecting ? .cancelled : .failed
            finish()
        }

        private func finish() {
            hold?.invalidate()
            hold = nil
            displayLink?.invalidate()
            displayLink = nil
            if selecting { endSelection?() }
            selecting = false
            anchorTouch = nil
            scrollTouch = nil
            scrubbing = false
            lastID = nil
        }

        override func reset() {
            finish()
            super.reset()
        }
    }

    func makeUIView(context: Context) -> Host {
        let view = Host()
        view.isUserInteractionEnabled = false
        updateUIView(view, context: context)
        return view
    }

    func updateUIView(_ view: Host, context: Context) {
        view.recognizer.beginSelection = begin
        view.recognizer.changeSelection = change
        view.recognizer.endSelection = end
        view.recognizer.isEnabled = enabled
    }

    static func dismantleUIView(_ view: Host, coordinator: ()) {
        view.recognizer.isEnabled = false
        view.recognizer.view?.removeGestureRecognizer(view.recognizer)
    }
}

/// One long-press menu for every entry cell in the enclosing scroll view.
/// Cells are resolved through their `VaultSelectionMarker`, so a lazy grid
/// does not build a separate hosting controller per cell while scrolling.
private struct VaultEntryContextMenuRegion: UIViewRepresentable {
    let menu: (UUID) -> UIMenu?

    final class Coordinator: NSObject, UIContextMenuInteractionDelegate {
        var menu: (UUID) -> UIMenu? = { _ in nil }
        lazy var interaction = UIContextMenuInteraction(delegate: self)
        private weak var marker: UIView?

        private func marker(at point: CGPoint, in root: UIView, from container: UIView) -> VaultSelectionMarker.Marker? {
            if let marker = root as? VaultSelectionMarker.Marker,
               marker.bounds.contains(marker.convert(point, from: container)) { return marker }
            for child in root.subviews.reversed() where !child.isHidden && child.alpha > 0 {
                if let marker = marker(at: point, in: child, from: container) { return marker }
            }
            return nil
        }

        func contextMenuInteraction(
            _ interaction: UIContextMenuInteraction,
            configurationForMenuAtLocation location: CGPoint
        ) -> UIContextMenuConfiguration? {
            guard let container = interaction.view,
                  let marker = marker(at: location, in: container, from: container),
                  let id = marker.entryID,
                  let menu = menu(id) else { return nil }
            self.marker = marker
            // Built once per presentation so library refreshes cannot reset
            // the open menu.
            return UIContextMenuConfiguration(identifier: id as NSUUID, previewProvider: nil) { _ in menu }
        }

        private func preview(for interaction: UIContextMenuInteraction) -> UITargetedPreview? {
            guard let container = interaction.view, let marker, marker.window != nil else { return nil }
            let frame = marker.convert(marker.bounds, to: container).insetBy(dx: -6, dy: -6)
            guard let snapshot = container.resizableSnapshotView(
                from: frame, afterScreenUpdates: false, withCapInsets: .zero
            ) else { return nil }
            let parameters = UIPreviewParameters()
            parameters.backgroundColor = .systemBackground
            parameters.visiblePath = UIBezierPath(roundedRect: snapshot.bounds, cornerRadius: 18)
            return UITargetedPreview(
                view: snapshot,
                parameters: parameters,
                target: UIPreviewTarget(container: container, center: CGPoint(x: frame.midX, y: frame.midY))
            )
        }

        func contextMenuInteraction(
            _ interaction: UIContextMenuInteraction,
            configuration: UIContextMenuConfiguration,
            highlightPreviewForItemWithIdentifier identifier: any NSCopying
        ) -> UITargetedPreview? {
            preview(for: interaction)
        }

        func contextMenuInteraction(
            _ interaction: UIContextMenuInteraction,
            configuration: UIContextMenuConfiguration,
            dismissalPreviewForItemWithIdentifier identifier: any NSCopying
        ) -> UITargetedPreview? {
            preview(for: interaction)
        }
    }

    final class Host: UIView {
        weak var coordinator: Coordinator?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard let interaction = coordinator?.interaction else { return }
            guard window != nil else {
                interaction.view?.removeInteraction(interaction)
                return
            }
            var ancestor = superview
            while let view = ancestor {
                if let scroll = view as? UIScrollView {
                    // Above the scroll view, so SwiftUI context menus inside it
                    // (manga shelves, folders) still get the first claim.
                    let container = scroll.superview ?? scroll
                    if interaction.view !== container { container.addInteraction(interaction) }
                    break
                }
                ancestor = view.superview
            }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> Host {
        let view = Host()
        view.isUserInteractionEnabled = false
        view.coordinator = context.coordinator
        context.coordinator.menu = menu
        return view
    }

    func updateUIView(_ view: Host, context: Context) {
        context.coordinator.menu = menu
    }

    static func dismantleUIView(_ view: Host, coordinator: Coordinator) {
        coordinator.interaction.view?.removeInteraction(coordinator.interaction)
    }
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

enum AllDashboardItem: Identifiable, Equatable, Sendable {
    case entry(VaultEntry)
    case manga(VaultFolder)

    var id: String {
        switch self {
        case .entry(let entry): "entry-\(entry.id.uuidString)"
        case .manga(let folder): "manga-\(folder.id.uuidString)"
        }
    }
}

enum StorageMediaFilter: String, Equatable, Sendable {
    case all, images, videos, links, documents, wallets, audio, notes
}

extension StorageMediaFilter {
    func matches(_ entry: VaultEntry) -> Bool {
        switch self {
        case .all: true
        case .images: entry.kind == .photo
        case .videos: entry.kind == .video
        case .links: entry.kind == .link
        case .documents: entry.kind == .document || entry.kind == .other || entry.kind == .comic || entry.kind == .ebook
        case .wallets: entry.isBitcoinWallet
        case .audio: entry.kind == .audio || (entry.kind == .other && entry.contentType.conforms(to: .audio))
        case .notes: entry.isSecureNote || entry.isMarkdownFile
        }
    }
}

enum StorageGrouping: String, CaseIterable, Equatable, Sendable {
    case none, date, type, name, size, folder
}

private struct StorageScopePreferences: Codable {
    var viewMode: String
    var sortOrder: String
    var grouping: String
    var mediaFilter: String

    init(
        viewMode: String,
        sortOrder: String,
        grouping: String,
        mediaFilter: String = StorageMediaFilter.all.rawValue
    ) {
        self.viewMode = viewMode
        self.sortOrder = sortOrder
        self.grouping = grouping
        self.mediaFilter = mediaFilter
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        viewMode = try container.decodeIfPresent(String.self, forKey: .viewMode) ?? StorageViewMode.grid.rawValue
        sortOrder = try container.decodeIfPresent(String.self, forKey: .sortOrder) ?? StorageSortOrder.newest.rawValue
        grouping = try container.decodeIfPresent(String.self, forKey: .grouping) ?? StorageGrouping.none.rawValue
        mediaFilter = try container.decodeIfPresent(String.self, forKey: .mediaFilter) ?? StorageMediaFilter.all.rawValue
    }
}

struct StorageEntryGroup: Identifiable, Equatable, Sendable {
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
    let supportsVideoCompression: Bool
    let isSocialPostArchive: Bool
    let isArchivableSocialPost: Bool
    let pinnedLocally: Bool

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
        supportsVideoCompression = entry.supportsVideoCompression
        isSocialPostArchive = entry.isSocialPostArchive
        isArchivableSocialPost = entry.isArchivableSocialPost
        pinnedLocally = entry.pinnedLocally == true
    }
}

@MainActor
private struct StableVaultEntryContextMenu {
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
    let removeDownload: () -> Void
    let downloadResolvedVideo: () -> Void
    let archiveFullPage: (() -> Void)?
    let retryArchive: (() -> Void)?
    let compress: (MediaCompressionChoice) -> Void
    let move: () -> Void
    let moveToTrash: (() -> Void)?
    let select: (() -> Void)?
    let restore: (() -> Void)?
    let deletePermanently: (() -> Void)?
    let removeFromRecent: (() -> Void)?

    func makeMenu() -> UIMenu {
        @MainActor func action(_ title: String, _ image: String, destructive: Bool = false, perform: @escaping () -> Void) -> UIAction {
            UIAction(title: title, image: UIImage(systemName: image), attributes: destructive ? .destructive : []) { _ in perform() }
        }
        @MainActor func section(_ title: String = "", _ children: [UIMenuElement]) -> UIMenu {
            UIMenu(title: title, options: .displayInline, children: children)
        }
        @MainActor func metadata(_ title: String, _ image: String) -> UIAction {
            UIAction(title: title, image: UIImage(systemName: image), attributes: .disabled) { _ in }
        }
        let quickActions = section("", [
            action(snapshot.favorite ? "Undo Favorite" : "Favorite", snapshot.favorite ? "star.slash" : "star", perform: toggleFavorite),
            action("Share", "square.and.arrow.up", perform: share)
        ])
        quickActions.preferredElementSize = .medium
        var fileActions: [UIMenuElement] = []
        if let select {
            fileActions.append(action("Select", "checkmark.circle", perform: select))
        }
        if snapshot.canMove {
            fileActions.append(action("Move", "folder", perform: move))
        }
        fileActions.append(action(snapshot.isHidden ? "Unhide" : "Hide", snapshot.isHidden ? "eye" : "eye.slash", perform: toggleHidden))
        if let moveToTrash {
            fileActions.append(action("Trash", "trash", destructive: true, perform: moveToTrash))
        }
        var children: [UIMenuElement] = [quickActions, section("", fileActions)]
        children.append(section("", [
            metadata(snapshot.originalName, snapshot.kind.systemImage),
            metadata(typeLabel, "doc.badge.ellipsis"),
            metadata(ByteCountFormatter.string(fromByteCount: snapshot.plainByteCount, countStyle: .file), "internaldrive"),
            metadata(snapshot.importedAt.formatted(date: .abbreviated, time: .shortened), "calendar")
        ]))
        if snapshot.kind == .comic {
            children.append(section("Reading Status", [
                action("Mark This Chapter and All Previous Chapters Read", "checkmark.circle.fill", perform: markComicReadThrough),
                action(snapshot.completedAt == nil ? "Mark Chapter Read" : "Mark Chapter Unread", snapshot.completedAt == nil ? "checkmark.circle" : "circle", perform: toggleComicRead)
            ]))
        }
        children.append(section("", [
            action("Open", "arrow.up.forward.app", perform: open),
            action("Details", "info.circle", perform: showDetails),
        ]))
        children.append(section("Storage", [
            snapshot.pinnedLocally
                ? action("Remove Download", "icloud.slash", perform: removeDownload)
                : action("Download", "icloud.and.arrow.down", perform: downloadOriginal)
        ]))
        if snapshot.kind == .link {
            var links: [UIMenuElement] = []
            if let archiveFullPage, !snapshot.isArchivableSocialPost {
                links.append(action("Archive Full Page", "doc.richtext", perform: archiveFullPage))
            }
            if let urlString = snapshot.linkResolvedVideoURL {
                links.append(action("Download Video", "arrow.down.circle", perform: downloadResolvedVideo))
                links.append(action("Copy Video URL", "doc.on.doc") { UIPasteboard.general.string = urlString })
            }
            if !links.isEmpty { children.append(section("Link", links)) }
        }
        if (snapshot.isSocialPostArchive || snapshot.isArchivableSocialPost), let retryArchive {
            children.append(section("Archive", [
                action("Retry Archive", "arrow.clockwise", perform: retryArchive)
            ]))
        }
        if snapshot.supportsVideoCompression {
            let choices: [(MediaCompressionChoice, String)] = [(.fullHD, "rectangle.ratio.16.to.9"), (.HD, "rectangle.compress.vertical")]
            children.append(UIMenu(title: "Compress", image: UIImage(systemName: "arrow.down.right.and.arrow.up.left"), children: choices.map { choice, icon in
                let savings = ByteCountFormatter.string(fromByteCount: choice.estimatedSavingsBytes(from: snapshot.plainByteCount), countStyle: .file)
                return action("\(choice.title) — Save about \(savings)", icon) { compress(choice) }
            }))
        }
        if let restore { children.append(action("Restore", "arrow.uturn.backward", perform: restore)) }
        if let deletePermanently { children.append(action("Delete Permanently", "trash.slash", destructive: true, perform: deletePermanently)) }
        if let removeFromRecent { children.append(section("", [action("Remove from Recent", "clock.badge.xmark", perform: removeFromRecent)])) }
        return UIMenu(children: children)
    }

    private var typeLabel: String {
        let pathExtension = URL(fileURLWithPath: snapshot.originalName).pathExtension
        let type = UTType(snapshot.contentTypeIdentifier)?.localizedDescription ?? snapshot.kind.rawValue.capitalized
        return pathExtension.isEmpty ? type : "\(pathExtension.uppercased()) • \(type)"
    }
}

final class VaultContextMenuCoordinator: NSObject, UIContextMenuInteractionDelegate {
    var menuProvider: () -> UIMenu?
    private var configuration: UIContextMenuConfiguration?

    init(menuProvider: @escaping () -> UIMenu?) {
        self.menuProvider = menuProvider
    }

    func contextMenuInteraction(_ interaction: UIContextMenuInteraction, configurationForMenuAtLocation location: CGPoint) -> UIContextMenuConfiguration? {
        if let configuration { return configuration }
        guard let menu = menuProvider() else { return nil }
        let snapshot = menu
        let configuration = UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { _ in snapshot }
        self.configuration = configuration
        return configuration
    }

    func contextMenuInteraction(_ interaction: UIContextMenuInteraction, willEndFor configuration: UIContextMenuConfiguration, animator: (any UIContextMenuInteractionAnimating)?) {
        self.configuration = nil
    }
}

private struct VaultItemContextMenuHost<Content: View>: UIViewControllerRepresentable {
    let content: Content
    let menuProvider: () -> UIMenu?

    func makeCoordinator() -> VaultContextMenuCoordinator {
        VaultContextMenuCoordinator(menuProvider: menuProvider)
    }

    func makeUIViewController(context: Context) -> UIHostingController<Content> {
        let controller = UIHostingController(rootView: content)
        controller.view.backgroundColor = .clear
        controller.safeAreaRegions = []
        controller.view.addInteraction(UIContextMenuInteraction(delegate: context.coordinator))
        return controller
    }

    func updateUIViewController(_ controller: UIHostingController<Content>, context: Context) {
        context.coordinator.menuProvider = menuProvider
        controller.rootView = content
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiViewController: UIHostingController<Content>, context: Context) -> CGSize? {
        uiViewController.sizeThatFits(in: CGSize(width: proposal.width ?? 320, height: proposal.height ?? UIView.layoutFittingExpandedSize.height))
    }
}

private extension View {
    func vaultItemContextMenu(_ menu: @autoclosure @escaping () -> UIMenu) -> some View {
        VaultItemContextMenuHost(content: self, menuProvider: menu)
    }

    func vaultItemContextMenu<SelectionMenu: View>(isSelecting: Bool, menu: @escaping () -> UIMenu, @ViewBuilder selectionMenu: () -> SelectionMenu) -> some View {
        VaultItemContextMenuHost(content: self, menuProvider: { isSelecting ? nil : menu() })
        .contextMenu {
                if isSelecting { selectionMenu() }
            }
    }
}

private struct PendingPermanentDeletion {
    let name: String
    let entryIDs: Set<UUID>
    let folderIDs: Set<UUID>
}

private struct VaultUndoToast: View {
    let message: String
    let undo: () -> Void
    let dismiss: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Text(message)
                .font(.subheadline.weight(.semibold))
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button("Undo", action: undo)
                .buttonStyle(.glassProminent)
                .controlSize(.small)
                .accessibilityIdentifier("UndoToastButton")
        }
        .padding(.leading, 16)
        .padding(.trailing, 8)
        .padding(.vertical, 8)
        .glassEffect(.regular, in: .capsule)
        .padding(.horizontal, 16)
        .contentShape(Rectangle())
        .simultaneousGesture(
            DragGesture(minimumDistance: 12).onEnded { value in
                if value.translation.height > 20 { dismiss() }
            }
        )
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("UndoToast")
    }
}

private struct SafariRequest: Identifiable {
    let id = UUID()
    let url: URL
}

private struct MoveFolderDestination: Identifiable {
    let folder: VaultFolder
    let path: String
    let isNearby: Bool
    var id: UUID { folder.id }
}

struct VaultHomeView: View {
    @ObservedObject var model: VaultViewModel
    @AppStorage(ContextHighlightColor.defaultsKey) private var highlightColor: ContextHighlightColor = .blue
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Binding var isImportingDocuments: Bool
    @Binding var isImportingMangaFolder: Bool
    @StateObject private var smbController = SMBMountController()
    @ObservedObject private var semanticSearch = VaultSemanticSearch.shared
    @State private var selectedPhotos: [PhotosPickerItem] = []
    @StateObject private var photoImportCoordinator = PhotoImportCoordinator()
    @State private var showPhotoPicker = false
    @State private var pendingPhotoDeletionIDs: [String] = []
    @State private var confirmPhotoDeletion = false
    @State private var previewURL: URL?
    @State private var openingSelection = VaultOpeningSelection()
    @State private var imagePreview: ImagePreviewRequest?
    @State private var viewedMediaID: UUID?
    @State private var scrollToEntryID: UUID?
    @State private var mediaPlayback: MediaPlaybackRequest?
    @State private var pdfReader: ReaderRequest?
    @State private var comicReader: ReaderRequest?
    @State private var epubReader: ReaderRequest?
    @State private var socialPostArchive: SocialPostArchiveRequest?
    @State private var isOpeningLinkPost = false
    @State private var safariRequest: SafariRequest?
    @State private var bunkrLocation: BunkrBrowserRequest?
    @State private var bunkrAlbumURLs: [UUID: URL] = [:]
    @State private var showBitcoinWalletImport = false
    @State private var bitcoinWallet: BitcoinWalletRequest?
    @State private var noteEditor: SecureNoteEditorRequest?
    @State private var webPageArchive: WebPageArchiveRequest?
    @State private var showLinkRotReport = false
    @State private var showVoiceMemoRecorder = false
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
    @State private var viewingTrash = false
    @State private var selectedTrashFolderID: UUID?
    @State private var isSelectingTrash = false
    @State private var selectedTrashEntryIDs: Set<UUID> = []
    @State private var selectedTrashSubfolderIDs: Set<UUID> = []
    @State private var confirmDeleteTrashSelection = false
    @State private var showSaveLink = false
    @State private var showArchiveWebPage = false
    @State private var archivePageText = ""
    @State private var showLinkeeperImport = false
    @State private var linkText = ""
    @State private var undoToastMessage: String?
    @State private var undoToastTask: Task<Void, Never>?
    @State private var pendingPermanentDeletion: PendingPermanentDeletion?
    @State private var showHiddenFolders = false
    @State private var hiddenFolderAuthenticationID: UUID?
    @State private var folderToUnlock: VaultFolder?
    @State private var folderAfterUnlock: VaultFolder?
    @State private var folderUnlockPIN = ""
    @State private var contextDetailsEntry: VaultEntry?
    @State private var contextShareItem: ViewerShareItem?
    @State private var editingMangaFolder: VaultFolder?
    @State private var mangaDetailsFolder: VaultFolder?
    @State private var viewingFavorites = false
    @State private var viewingFolderFavorites = false
    @State private var viewingRecents = false
    @State private var showLargeFileReview = false
    @State private var showMangaReadingManager = false
    @State private var showMangaSourceBrowser = false
    @State private var showOperationsLog = false
    @State private var showStatusTooltip = false
    @State private var showSettings = false
    @State private var viewingTwitter = false
    @State private var showSearchField = false
    @FocusState private var searchFieldFocused: Bool
    @State private var showDuplicateReview = false
    @State private var showSelectedItems = false
    @State private var moveItemsRequest: MoveItemsRequest?
    @State private var selectionOrder: [UUID] = []
    @State private var dragSelectionRange: VaultSelectionRange?
    @State private var scopePreferences: [String: StorageScopePreferences] = [:]
    @State private var renderedQueryResult: VaultLibraryQueryResult?
    @State private var filterTask: Task<Void, Never>?
    @State private var requestedFilterKey: FilterSnapshotKey?
    @State private var displayedFilterKey: FilterSnapshotKey?
    @State private var filterGeneration = 0
    @State private var filterCache = BoundedCache<FilterSnapshotKey, VaultLibraryQueryResult>(limit: 12)
    @State private var recentEntryIDs: [UUID] = []
    @State private var editingSMBMount: SMBMount?
    @State private var showNewSMBMount = false
    @State private var smbMountPendingRemoval: SMBMount?
    @State private var searchText = ""
    @State private var searchAllFiles = false
    @AppStorage("storage.gridColumnCount") private var gridColumnCount = 3
    @State private var socialSource: SocialSourceSelection?
    private var columns: [GridItem] {
        Array(repeating: GridItem(.flexible(minimum: 0), spacing: StorageGridMetrics.spacing), count: min(4, max(2, gridColumnCount)))
    }

    private var isBrowsingSMB: Bool { smbController.selectedMount != nil }
    private var hasSearchQuery: Bool {
        !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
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

    private var filteredEntries: [VaultEntry] { renderedQueryResult?.entries ?? [] }

    private func rebuildFilteredEntrySnapshot() {
        let key = filterSnapshotKey
        if let displayedFilterKey, displayedFilterKey.visibilityRevision != key.visibilityRevision {
            isSelecting = false
            selectedIDs.removeAll()
            selectionOrder.removeAll()
        }
        guard !isSelecting else { return }
        guard requestedFilterKey != key else { return }
        let previousKey = displayedFilterKey
        requestedFilterKey = key
        filterTask?.cancel()
        filterGeneration &+= 1
        let generation = filterGeneration
        if let previousKey, previousKey.libraryRevision != key.libraryRevision
            || previousKey.visibilityRevision != key.visibilityRevision
            || previousKey.searchRevision != key.searchRevision
            || previousKey.semanticRevision != key.semanticRevision {
            filterCache.removeAll()
        }
        if let previousKey, previousKey.visibilityRevision != key.visibilityRevision {
            renderedQueryResult = nil
        }
        if let cached = filterCache.value(for: key) {
            applyFilteredSnapshot(cached, key: key)
            return
        }
        let snapshot = model.libraryQuerySnapshot
        let media = mediaFilter
        let order = sortOrder
        let group = grouping
        let source = activeSocialSource
        let worker = Task.detached(priority: .userInitiated) {
            #if DEBUG
            if ProcessInfo.processInfo.arguments.contains("-ui-testing-content"),
               ProcessInfo.processInfo.environment["UI_TEST_FOLDER_QUERY_DELAY"] == "1" {
                do { try await Task.sleep(for: .milliseconds(600)) }
                catch { return nil as VaultLibraryQueryResult? }
            }
            #endif
            if !key.searchQuery.isEmpty {
                do { try await Task.sleep(for: .milliseconds(120)) }
                catch { return nil as VaultLibraryQueryResult? }
            }
            guard !Task.isCancelled else { return nil }
            let semantic = key.searchQuery.isEmpty ? [:] : await VaultSemanticSearch.shared.scores(for: key.searchQuery)
            guard !Task.isCancelled else { return nil }
            let result = snapshot.build(folderID: key.folderID, favorites: key.favorites,
                                        mediaFilter: media, sortOrder: order, search: key.searchQuery, grouping: group,
                                        source: source, semanticScores: semantic)
            guard !Task.isCancelled else { return nil }
            return result
        }
        filterTask = Task {
            let result = await withTaskCancellationHandler {
                await worker.value
            } onCancel: {
                worker.cancel()
            }
            guard !Task.isCancelled, generation == filterGeneration, !isSelecting,
                  let result else { return }
            filterCache.insert(result, for: key)
            applyFilteredSnapshot(result, key: key)
        }
    }

    private func applyFilteredSnapshot(_ result: VaultLibraryQueryResult, key: FilterSnapshotKey) {
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            displayedFilterKey = key
            renderedQueryResult = result
        }
        model.setThumbnailPrefetchOrder(
            result.groups.isEmpty ? result.orderedEntries : result.groups.flatMap(\.entries)
        )
    }

    private var isFolderSnapshotReady: Bool {
        guard let displayedFilterKey else { return false }
        let key = filterSnapshotKey
        return displayedFilterKey.folderID == key.folderID
            && displayedFilterKey.favorites == key.favorites
            && displayedFilterKey.visibilityRevision == key.visibilityRevision
    }

    private var searchFilterPills: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                Menu {
                    ForEach(Self.searchFilters, id: \.filter) { item in
                        Button {
                            changeMediaFilter(item.filter)
                        } label: {
                            Label(item.title, systemImage: mediaFilter == item.filter ? "checkmark" : item.icon)
                        }
                        .accessibilityIdentifier("SearchFilter-\(item.filter.rawValue)")
                    }
                } label: {
                    Label("Filter", systemImage: "line.3.horizontal.decrease")
                        .font(.subheadline.weight(.semibold))
                        .vaultCompactPillLabel()
                }
                .buttonStyle(.glass)
                .tint(mediaFilter == .all ? .primary : highlightColor.color)
                .accessibilityIdentifier("SearchFilterMenu")
                Menu {
                    if model.selectedFolderID != nil {
                        Button {
                            searchAllFiles = false
                        } label: {
                            Label("This Folder", systemImage: searchAllFiles ? "folder" : "checkmark")
                        }
                    }
                    Button {
                        searchAllFiles = true
                    } label: {
                        Label("All Files", systemImage: searchAllFiles || model.selectedFolderID == nil ? "checkmark" : "square.grid.2x2")
                    }
                } label: {
                    Label("Search", systemImage: "magnifyingglass")
                        .font(.subheadline.weight(.semibold))
                        .vaultCompactPillLabel()
                }
                .buttonStyle(.glass)
                .accessibilityIdentifier("SearchScopeMenu")
                if !isSelecting, !viewingTrash, !isBrowsingSMB, !filteredEntries.isEmpty {
                    Button {
                        withAnimation(.snappy) { beginSelection() }
                    } label: {
                        Label("Select", systemImage: "checkmark.circle")
                            .font(.subheadline.weight(.semibold))
                            .vaultCompactPillLabel()
                    }
                    .buttonStyle(.glass)
                    .accessibilityIdentifier("SearchSelectButton")
                }
                SemanticSearchStatusPill(search: semanticSearch) { semanticSearch.searchStarted(model: model) }

            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
        }
        .accessibilityIdentifier("SearchFilterPills")
    }

    private static let searchFilters: [(filter: StorageMediaFilter, title: String, icon: String)] = [
        (.all, "All", "square.grid.2x2"),
        (.images, "Images", "photo"),
        (.videos, "Videos", "video"),
        (.links, "Links", "link"),
        (.documents, "Documents", "doc"),
        (.audio, "Audio", "waveform"),
        (.notes, "Notes", "note.text"),
        (.wallets, "Wallets", "bitcoinsign.circle")
    ]

    private var viewMode: StorageViewMode {
        StorageViewMode(rawValue: scopePreferences[renderedPreferenceScopeKey]?.viewMode ?? "") ?? .grid
    }
    private var sortOrder: StorageSortOrder {
        StorageSortOrder(rawValue: scopePreferences[preferenceScopeKey]?.sortOrder ?? "") ?? .newest
    }
    private var mediaFilter: StorageMediaFilter {
        StorageMediaFilter(rawValue: scopePreferences[preferenceScopeKey]?.mediaFilter ?? "") ?? .all
    }

    private var filterSnapshotKey: FilterSnapshotKey {
        FilterSnapshotKey(
            libraryRevision: model.libraryRevision,
            searchRevision: hasSearchQuery ? model.searchRevision : 0,
            semanticRevision: hasSearchQuery ? semanticSearch.revision : 0,
            visibilityRevision: model.visibilityRevision,
            sortOrder: sortOrder.rawValue,
            grouping: grouping.rawValue,
            folderID: hasSearchQuery && searchAllFiles ? nil : model.selectedFolderID,
            favorites: viewingFavorites || viewingFolderFavorites,
            mediaFilter: mediaFilter.rawValue,
            searchQuery: searchText,
            socialSource: activeSocialSource?.key ?? ""
        )
    }
    /// The source pills only filter a plain folder view; search and
    /// favorites keep their own scope.
    private var activeSocialSource: SocialSourceSelection? {
        guard model.selectedFolderID != nil, !hasSearchQuery, !viewingFavorites, !viewingFolderFavorites else { return nil }
        return socialSource
    }
    private var selectionScopeKey: SelectionScopeKey {
        SelectionScopeKey(
            folderID: model.selectedFolderID,
            favorites: viewingFavorites || viewingFolderFavorites,
            mediaFilter: mediaFilter.rawValue,
            searchQuery: searchText,
            viewingTrash: viewingTrash,
            trashFolderID: selectedTrashFolderID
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
    private var renderedPreferenceScopeKey: String {
        guard let displayedFilterKey else { return preferenceScopeKey }
        if displayedFilterKey.favorites && displayedFilterKey.folderID == nil { return "favorites" }
        return displayedFilterKey.folderID.map { "folder:" + $0.uuidString } ?? "all"
    }
    private var orderedEntries: [VaultEntry] { renderedQueryResult?.orderedEntries ?? [] }
    private var dashboardItems: [AllDashboardItem] { renderedQueryResult?.dashboard ?? [] }
    private var selectedEntries: [VaultEntry] { filteredEntries.filter { selectedIDs.contains($0.id) } }
    private var trashSelectionEntryIDs: [VaultEntry] { currentTrashEntries.filter { selectedTrashEntryIDs.contains($0.id) } }
    private var trashSelectionCount: Int { selectedTrashEntryIDs.count + selectedTrashSubfolderIDs.count }
    private var allTrashVisibleSelected: Bool {
        let allFolderIDs = Set(currentTrashFolders.map(\.id))
        let allEntryIDs = Set(currentTrashEntries.map(\.id))
        return !allFolderIDs.isEmpty || !allEntryIDs.isEmpty
            ? (selectedTrashSubfolderIDs == allFolderIDs && selectedTrashEntryIDs == allEntryIDs)
            : false
    }
    private var trashSelectionScopeKey: SelectionScopeKey {
        SelectionScopeKey(
            folderID: nil,
            favorites: false,
            mediaFilter: "trash",
            searchQuery: "",
            viewingTrash: true,
            trashFolderID: selectedTrashFolderID
        )
    }
    private var selectedEntriesAreAllHidden: Bool {
        !selectedEntries.isEmpty && selectedEntries.allSatisfy(model.entryIsInHiddenFolder)
    }
    private var allVisibleEntriesAreSelected: Bool {
        !filteredEntries.isEmpty && selectedIDs == Set(filteredEntries.map(\.id))
    }
    private var recentsPillAvailable: Bool { !recentDashboardItems.isEmpty || viewingRecents }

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
        return dashboardItems
    }

    private var entryGroups: [StorageEntryGroup] { renderedQueryResult?.groups ?? [] }

    /// Source pills follow the folder that is on screen, so they never show
    /// a previous folder's platforms while the next one loads.
    private var socialSourceGroups: [SocialSourceGroup] {
        guard let displayedFilterKey, displayedFilterKey.folderID == model.selectedFolderID,
              model.selectedFolderID != nil, !hasSearchQuery else { return [] }
        return renderedQueryResult?.sourceGroups ?? []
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
            !model.folderIsInHiddenHierarchy($0)
        }
        // The primary pill row is a stable top-level directory row. Nested folders
        // are rendered by FolderPillBar in separate rows and are never promoted here.
        let topLevel = accessible.filter { $0.parentID == nil }.sortedByUserOrder()
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return topLevel }
        return accessible.filter { model.folder($0, matchesSearch: query) }.sortedByUserOrder()
    }

    private var folderPillBar: some View {
        let folders = model.currentFolders
        return FolderPillBar(
            folders: visibleFolders,
            hiddenFolders: showHiddenFolders ? folders.filter { folder in
                folder.hiddenFolder && folder.parentID
                    .flatMap(model.folder(withID:))
                    .map(model.folderIsInHiddenHierarchy) != true
            }.sortedByUserOrder() : [],
            revealHiddenFolders: toggleHiddenFolderVisibility,
            allFolders: showHiddenFolders ? folders : folders.filter {
                !model.folderIsInHiddenHierarchy($0)
            },
            selectedFolderID: model.selectedFolderID,
            viewingTwitter: viewingTwitter,
            openTwitter: {
                if viewingTwitter { closeInlineBrowser() }
                else {
                    closeInlineBrowser()
                    withAnimation(.snappy) { viewingTwitter = true }
                }
            },
            smbMounts: smbController.mounts,
            selectedSMBMountID: smbController.selectedMountID,
            viewingFavorites: viewingFavorites,
            isViewingFolderFavorites: viewingFolderFavorites,
            showsFavoritesPill: favoritesAvailableInScope,
            exitFolderFavorites: {
                withAnimation(.snappy) { viewingFolderFavorites = false }
            },
            mediaFilter: mediaFilter,
            viewingTrash: viewingTrash,
            trashCount: model.trashedEntries.count,
            folderCounts: model.folderItemCounts,
            bunkrAlbums: bunkrAlbumPills,
            selectedBunkrAlbumID: bunkrLocation?.entry.id,
            selectBunkrAlbum: { album in
                if bunkrLocation?.entry.id == album.id {
                    closeInlineBrowser()
                } else if let entry = model.entry(withID: album.id) {
                    openBunkrAlbum(entry: entry, url: album.url)
                }
            },
            selectHome: {
                closeInlineBrowser()
                viewingRecents = false
                withAnimation(.snappy) { smbController.deselect(); viewingFavorites = false; viewingTrash = false; model.goHome(); changeMediaFilter(.all) }
                endTrashSelection()
            },
            selectFavorites: {
                closeInlineBrowser()
                viewingRecents = false
                smbController.deselect()
                endTrashSelection()
                if model.selectedFolderID != nil {
                    withAnimation(.snappy) {
                        viewingFavorites = false
                        viewingFolderFavorites.toggle()
                    }
                } else {
                    withAnimation(.snappy) {
                        viewingFolderFavorites = false
                        viewingFavorites = true
                        viewingTrash = false
                        model.goHome()
                    }
                }
            },
            viewingRecents: viewingRecents,
            showsRecentsPill: recentsPillAvailable,
            selectRecents: {
                closeInlineBrowser()
                smbController.deselect()
                endTrashSelection()
                withAnimation(.snappy) {
                    viewingFavorites = false
                    viewingTrash = false
                    viewingRecents = true
                    model.goHome()
                }
            },
            selectFolder: {
                closeInlineBrowser()
                smbController.deselect()
                viewingFavorites = false
                viewingRecents = false
                viewingTrash = false
                endTrashSelection()
                requestOpenFolder($0)
            },
            selectSMBMount: { mount in
                closeInlineBrowser()
                viewingRecents = false
                withAnimation(.snappy) {
                    viewingFavorites = false
                    viewingTrash = false
                    model.goHome()
                    smbController.select(mount)
                }
            },
            refreshSMBMount: { mount in Task { await smbController.refresh(mountID: mount.id, path: mount.rootPath) } },
            editSMBMount: { editingSMBMount = $0 },
            removeSMBMount: { smbMountPendingRemoval = $0 },
            openTrash: {
                closeInlineBrowser()
                viewingRecents = false
                withAnimation(.snappy) {
                    smbController.deselect()
                    viewingFavorites = false
                    viewingTrash = true
                    selectedTrashFolderID = nil
                    model.goHome()
                }
                endSelection()
                endTrashSelection()
            },
            changeIcon: model.changeFolderIcon,
            showingHiddenFolders: showHiddenFolders,
            reorderFolders: applyFolderReorder,
            editFolder: beginEditingFolder,
            moveFolder: model.moveFolder,
            organizeInput: { _ in Task { await model.organizeInputBySource() } },
            moveFolderToTrash: { folderPendingDeletion = $0 },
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
            },
            sourceGroups: socialSourceGroups,
            selectedSource: activeSocialSource,
            selectSource: { value in
                endSelection()
                withAnimation(.snappy) { socialSource = value }
            }
        )
        .frame(maxWidth: .infinity)
        .allowsHitTesting(true)
    }

    private var rootAndFolderPillBars: some View {
        folderPillBar
    }

    private func toggleSearchField() {
        withAnimation(.snappy) {
            showSearchField.toggle()
            if !showSearchField { searchText = "" }
        }
        searchFieldFocused = showSearchField
    }

    private var librarySearchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField("Search files, links, books, and folders", text: $searchText)
                .focused($searchFieldFocused)
                .submitLabel(.search)
                .autocorrectionDisabled()
                .accessibilityAddTraits(.isSearchField)
            if !searchText.isEmpty {
                Button { searchText = "" } label: { Image(systemName: "xmark.circle.fill") }
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("Clear Search")
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
        .glassEffect(.regular.interactive(), in: .capsule)
        .padding(.horizontal, 16).padding(.vertical, 6)
        .transition(.move(edge: .top).combined(with: .opacity))
    }

    private var emptyStateDescription: String {
        if mediaFilter == .all {
            return "Add photos, videos, links, documents, or a Bitcoin wallet. They are saved locally first, then synced to iCloud."
        }
        return "There aren’t any \(mediaFilterTitle.lowercased()) in this location."
    }

    private var activityToolbarButton: some View {
        NotificationsButton(transferState: model.entryTransferState) {
            showStatusTooltip = false
            showOperationsLog = true
        }
    }

    private var selectionOptionsMenu: some View {
        Menu {
            selectionManagementActions
        } label: {
            Image(systemName: "ellipsis")
                .frame(width: 28, height: 28)
        }
        .disabled(selectedIDs.isEmpty)
        .accessibilityLabel("Selected item options")
    }

    private func selectItems() {
        if viewingTrash {
            beginTrashSelection()
        } else if !shelfFolders.isEmpty {
            showMangaReadingManager = true
        } else {
            beginSelection()
        }
    }

    private var isTrashSelectAllDisabled: Bool { currentTrashFolders.isEmpty && currentTrashEntries.isEmpty }

    @ViewBuilder
    private var scrollBodyContent: some View {
        if isBrowsingSMB {
            SMBRemoteBrowserContent(controller: smbController) { item in
                Task {
                    if let url = await smbController.download(item) { previewURL = url }
                }
            }
        } else if viewingTrash {
            trashContent
        } else if viewingRecents, model.selectedFolderID == nil {
            recentsCombinedContent
        } else if renderedQueryResult == nil || (!isFolderSnapshotReady && filteredEntries.isEmpty && dashboardItems.isEmpty) {
            ProgressView()
                .frame(maxWidth: .infinity)
                .padding(.top, 80)
        } else if displayedFilterKey?.favorites == true {
            favoritesCombinedContent
        } else if displayedFilterKey?.folderID == nil {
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
                .tint(highlightColor.color)
            } else {
                Button("Show All") {
                    withAnimation(.snappy) { changeMediaFilter(.all) }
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
        if displayedFilterKey?.favorites == true, displayedFilterKey?.folderID != nil { return [] }
        if displayedFilterKey?.favorites == true {
            return model.currentFolders.filter { $0.favorite && folderIsVisibleInDashboard($0) }
                .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        }
        guard let selected = displayedFilterKey?.folderID,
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

    private var bunkrAlbumScanKey: String {
        [model.isUnlocked.description, model.libraryRevision.description, model.selectedFolderID?.uuidString ?? "root", String(bunkrAlbumCandidates.count)].joined(separator: "-")
    }

    private var bunkrAlbumCandidates: [VaultEntry] {
        guard !isBrowsingSMB, !viewingFavorites, !viewingTrash else { return [] }
        return model.indexedLinkEntries(inFolder: model.selectedFolderID)
    }

    private var bunkrAlbumPills: [BunkrAlbumPill] {
        bunkrAlbumCandidates.compactMap { entry in
            guard let url = bunkrAlbumURLs[entry.id] else { return nil }
            let name = [entry.linkTitle, entry.originalName]
                .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .first(where: { !$0.isEmpty }) ?? "Bunkr"
            return BunkrAlbumPill(id: entry.id, name: name, url: url)
        }
    }

    private func refreshBunkrAlbumLinks() async {
        let resolved = await model.bunkrSourceURLs(for: bunkrAlbumCandidates)
        guard !Task.isCancelled, resolved != bunkrAlbumURLs else { return }
        bunkrAlbumURLs = resolved
    }

    private func openBunkrAlbum(entry: VaultEntry, url: URL) {
        guard bunkrLocation?.entry.id != entry.id else { return }
        markOpened(entry)
        withAnimation(.snappy) {
            viewingTwitter = false
            bunkrLocation = BunkrBrowserRequest(entry: entry, sourceURL: url)
        }
    }

    private func closeInlineBrowser() {
        guard bunkrLocation != nil || viewingTwitter else { return }
        withAnimation(.snappy) {
            bunkrLocation = nil
            viewingTwitter = false
        }
    }

    @ViewBuilder
    private var librarySurface: some View {
        if let request = bunkrLocation {
            AnyView(
                VStack(spacing: 0) {
                    if !hasSearchQuery { rootAndFolderPillBars }
                    BunkrBrowserView(model: model, request: request)
                }
                .background(Color(.systemBackground))
            )
        } else if viewingTwitter {
            AnyView(
                VStack(spacing: 0) {
                    if !hasSearchQuery { rootAndFolderPillBars }
                    XMediaBrowser(model: model, embedded: true)
                }
                .background(Color(.systemBackground))
            )
        } else {
        ScrollViewReader { proxy in
            ScrollView {
                Color.clear
                    .frame(height: 0)
                    .id("library-scroll-top")
                LazyVStack(spacing: 0, pinnedViews: [.sectionHeaders]) {
                if showSearchField { librarySearchField }
                Section {
                scrollBodyContent
                    .padding(.top, hasSearchQuery ? 0 : 16)
                    .allowsHitTesting(isBrowsingSMB || viewingTrash || isFolderSnapshotReady)
                    .transaction { $0.animation = nil }
                    .background(VaultRangeSelectionGesture(
                        enabled: isSelecting && !viewingTrash && !isBrowsingSMB,
                        begin: beginRangeSelection,
                        change: updateRangeSelection,
                        end: finishRangeSelection
                    ))
                    .background(VaultEntryContextMenuRegion(menu: entryMenu(for:)))
                } header: {
                    if !hasSearchQuery {
                        rootAndFolderPillBars
                    }
                }
                }
            }
            .sensoryFeedback(.selection, trigger: selectedIDs)
            .background(Color(.systemBackground))
            .scrollEdgeEffectStyle(.soft, for: .all)
            .onChange(of: libraryLocationID) { _, _ in searchAllFiles = false }
            .onChange(of: scrollToEntryID) { _, id in
                guard let id else { return }
                scrollToEntryID = nil
                var transaction = Transaction()
                transaction.disablesAnimations = true
                withTransaction(transaction) { proxy.scrollTo(id, anchor: .center) }
            }
            .onChange(of: showSearchField) { _, shown in
                guard shown else { return }
                withAnimation(.snappy) { proxy.scrollTo("library-scroll-top", anchor: .top) }
            }
            .onChange(of: displayedFilterKey?.folderID) { _, _ in
                var transaction = Transaction()
                transaction.disablesAnimations = true
                withTransaction(transaction) { proxy.scrollTo("library-scroll-top", anchor: .top) }
            }
            }
        }
    }

    private var libraryWithDestinations: some View {
        librarySurface
            .navigationDestination(item: $socialPostArchive) { SocialPostArchiveView(model: model, request: $0) }
            .navigationDestination(item: $noteEditor) { SecureNoteEditorView(model: model, request: $0) }
            .overlay {
                if isOpeningLinkPost {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text("Opening post…").font(.subheadline.weight(.medium))
                    }
                    .padding(.horizontal, 18)
                    .padding(.vertical, 14)
                    .glassEffect(.regular, in: .capsule)
                    .shadow(color: .black.opacity(0.15), radius: 12, y: 4)
                    .transition(.opacity.combined(with: .scale(scale: 0.96)))
                }
            }
            .animation(.easeOut(duration: 0.2), value: isOpeningLinkPost)
    }

    var body: some View {
        libraryWithDestinations
        .safeAreaInset(edge: .top, spacing: 0) {
            if hasSearchQuery {
                searchFilterPills
            }
        }
        .quickLookPreview($previewURL)
        .fullScreenCover(item: $imagePreview, onDismiss: {
            if let id = viewedMediaID { scrollToEntryID = id }
            viewedMediaID = nil
        }) { request in
            ImageViewer(model: model, request: request, viewedID: $viewedMediaID)
        }
        .fullScreenCover(item: $mediaPlayback) { request in
            MediaPlaybackLoadingView(model: model, request: request)
        }
        .fullScreenCover(item: $pdfReader) { PDFReaderView(model: model, request: $0) }
        .fullScreenCover(item: $comicReader) { ComicReaderView(model: model, request: $0) }
        .fullScreenCover(item: $epubReader) { EPUBReaderView(model: model, request: $0) }
        .fullScreenCover(item: $bitcoinWallet) { BitcoinWalletView(request: $0) }
        .fullScreenCover(item: $webPageArchive) { WebPageArchiveReaderView(model: model, request: $0) }
        .task {
            #if DEBUG
            if ProcessInfo.processInfo.arguments.contains("-ui-testing"),
               ProcessInfo.processInfo.environment["UI_TEST_ARCHIVED_WEB_PREVIEW"] == "1" {
                let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
                let document = WebPageArchiveDocument(version: 1, title: "Saved article", sourceURL: "https://example.com/article", fetchedAt: Date(), paragraphs: ["This is the archived content. It remains above the live website preview."])
                let entry = VaultEntry(id: UUID(), originalName: "article.contextpage", contentTypeIdentifier: "com.bryce.context.page", importedAt: Date(), plainByteCount: 1, encryptedByteCount: 1, blobName: "fixture", kind: .document)
                webPageArchive = WebPageArchiveRequest(entry: entry, page: LoadedWebPage(document: document, heroURL: nil, extractionRoot: root))
            }
            #endif
        }
        .task(id: bunkrAlbumScanKey) {
            await refreshBunkrAlbumLinks()
        }
        .navigationTitle(libraryNavigationTitle)
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackgroundVisibility(.hidden, for: .navigationBar)
        .toolbar {
            if (model.selectedFolderID != nil || isBrowsingSMB || bunkrLocation != nil || viewingTwitter) && !isSelecting {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        if bunkrLocation != nil || viewingTwitter {
                            closeInlineBrowser()
                        } else {
                            withAnimation(.snappy) {
                                if isBrowsingSMB { smbController.goUp() }
                                else if viewingFolderFavorites { viewingFolderFavorites = false }
                                else { model.goUpFolder() }
                            }
                        }
                    } label: { Image(systemName: "chevron.left") }
                        .accessibilityLabel("Back")
                }
            }

            if isSelectingTrash && viewingTrash {
                ToolbarItem(placement: .bottomBar) {
                    Button { toggleTrashSelectAll() } label: { Image(systemName: "checkmark.circle") }
                        .disabled(isTrashSelectAllDisabled)
                        .accessibilityLabel("Select All Trash")
                }
                ToolbarItem(placement: .bottomBar) {
                    Button {
                        model.restoreFromTrash(entryIDs: selectedTrashEntryIDs, folderIDs: selectedTrashSubfolderIDs)
                        endTrashSelection()
                    } label: { Image(systemName: "arrow.uturn.backward") }
                        .disabled(trashSelectionCount == 0)
                        .accessibilityLabel("Restore Selected Trash Items")
                }
                ToolbarSpacer(.flexible, placement: .bottomBar)
                ToolbarItem(placement: .bottomBar) {
                    Text("Selected (\(trashSelectionCount))")
                        .font(.body.weight(.semibold))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("TrashSelectedItemsSummary")
                        .accessibilityLabel("\(trashSelectionCount) trash items selected")
                }
                ToolbarSpacer(.flexible, placement: .bottomBar)
                ToolbarItem(placement: .bottomBar) {
                    Button(role: .destructive) { confirmDeleteTrashSelection = true } label: { Image(systemName: "trash") }
                        .tint(.red)
                        .disabled(trashSelectionCount == 0)
                        .accessibilityLabel("Delete Selected Trash Items")
                }
            } else if isSelecting {
                ToolbarItem(placement: .bottomBar) {
                    Button {
                        moveItemsRequest = MoveItemsRequest(
                            entryIDs: selectedIDs,
                            sourceFolderID: model.selectedFolderID,
                            endsSelectionAfterMove: true
                        )
                    } label: { Image(systemName: "folder") }
                        .disabled(selectedIDs.isEmpty)
                        .accessibilityLabel("Move Selected")
                }
                ToolbarSpacer(.flexible, placement: .bottomBar)
                ToolbarItem(placement: .bottomBar) {
                    Button { showSelectedItems = true } label: {
                        Text("Show Selected (\(selectedIDs.count))")
                            .font(.body.weight(.semibold))
                            .monospacedDigit()
                    }
                    .disabled(selectedIDs.isEmpty)
                    .accessibilityIdentifier("SelectedItemsSummary")
                    .accessibilityLabel("\(selectedIDs.count) selected. Review selected items")
                }
                ToolbarSpacer(.flexible, placement: .bottomBar)
                ToolbarItem(placement: .bottomBar) {
                    Button(role: .destructive, action: moveSelectionToTrash) { Image(systemName: "trash") }
                        .tint(.red)
                        .disabled(selectedIDs.isEmpty)
                        .accessibilityLabel("Move Selected to Trash")
                }
            }

            if isSelectingTrash && viewingTrash {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button {
                        toggleTrashSelectAll()
                    } label: {
                        Image(systemName: allTrashVisibleSelected ? "checklist.unchecked" : "checklist.checked")
                            .frame(width: 28, height: 28)
                    }
                    .disabled(isTrashSelectAllDisabled)
                    .accessibilityLabel(allTrashVisibleSelected ? "Deselect All" : "Select All")
                    Button {
                        endTrashSelection()
                    } label: {
                        Image(systemName: "checkmark")
                            .fontWeight(.semibold)
                            .frame(width: 28, height: 28)
                    }
                    .accessibilityLabel("Done Editing Trash")
                }
            } else if isSelecting {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button {
                        toggleSelectAll()
                    } label: {
                        Image(systemName: allVisibleEntriesAreSelected ? "checklist.unchecked" : "checklist.checked")
                            .frame(width: 28, height: 28)
                    }
                    .disabled(filteredEntries.isEmpty)
                    .accessibilityLabel(allVisibleEntriesAreSelected ? "Deselect All" : "Select All")
                    Button {
                        endSelection()
                    } label: {
                        Image(systemName: "checkmark")
                            .fontWeight(.semibold)
                            .frame(width: 28, height: 28)
                    }
                    .accessibilityLabel("Done Editing")
                    selectionOptionsMenu
                }
            } else {
                if bunkrLocation == nil && !viewingTwitter {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button(action: toggleSearchField) {
                            Image(systemName: showSearchField ? "xmark" : "magnifyingglass")
                                .foregroundStyle(Color(.label))
                                .frame(width: 36, height: 36)
                        }
                        .tint(Color(.label))
                        .accessibilityLabel(showSearchField ? "Close Search" : "Search")
                    }
                    ToolbarSpacer(.fixed, placement: .topBarTrailing)
                    ToolbarItem(placement: .topBarTrailing) {
                        optionsMenu
                            .frame(width: 36, height: 36)
                    }
                }
            }

        }
        .photosPicker(
            isPresented: $showPhotoPicker,
            selection: $selectedPhotos,
            maxSelectionCount: nil,
            selectionBehavior: .default,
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
        .onChange(of: model.selectedFolderID) { _, _ in
            viewingFolderFavorites = false
            socialSource = nil
        }
        .onChange(of: viewingFavorites) { _, _ in viewingFolderFavorites = false }
        .onChange(of: viewingTrash) { _, _ in viewingFolderFavorites = false }
        .onChange(of: smbController.selectedMountID) { _, _ in viewingFolderFavorites = false }
        .onChange(of: folderFavoritesAvailable) { _, available in
            if viewingFolderFavorites && !available {
                withAnimation(.snappy) { viewingFolderFavorites = false }
            }
        }
        .onChange(of: model.pendingSearchQuery) { _, query in
            guard let query else { return }
            model.pendingSearchQuery = nil
            model.goHome()
            viewingFavorites = false
            searchText = query
        }
        .onChange(of: model.pendingMangaResume, initial: true) { _, resume in
            guard let resume else { return }
            model.pendingMangaResume = nil
            guard comicReader == nil, var entry = model.entry(withID: resume.entryID), entry.deletedAt == nil else { return }
            entry.lastPageIndex = resume.page
            openEntry(entry)
        }
        .onChange(of: selectionScopeKey) { _, _ in
            endSelection()
            rebuildFilteredEntrySnapshot()
        }
        .onChange(of: trashSelectionScopeKey) { _, _ in
            endTrashSelection()
        }
        .onChange(of: hasSearchQuery) { _, searching in
            if searching { semanticSearch.searchStarted(model: model) }
        }
        .onChange(of: filterSnapshotKey) { _, _ in
            // Background metadata/download completions advance libraryRevision.
            // Keep the frozen snapshot while selecting so those completions cannot
            // dismiss selection or move cells underneath the user's finger.
            rebuildFilteredEntrySnapshot()
        }
        .onDisappear {
            openingSelection.invalidate()
            filterTask?.cancel()
            requestedFilterKey = nil
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { smbController.scheduleAutomaticRefresh() }
            if phase == .background || (phase == .inactive && !VaultBiometrics.promptInFlight) {
                if phase == .background { hiddenFolderAuthenticationID = nil }
                dismissProtectedViewers()
                hideHiddenFolders()
            }
        }
        .modifier(HomeAlertsModifier(host: self))
        .modifier(HomeSheetsModifier(host: self))
    }

    /// The home screen alert stack, split out of body so the Swift type-checker handles each chain independently.
    fileprivate func applyHomeAlerts<Content: View>(to content: Content) -> some View {
        content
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
        .alert("Archive Web Page", isPresented: $showArchiveWebPage) {
            TextField("https://example.com/article", text: $archivePageText)
                .textInputAutocapitalization(.never)
                .keyboardType(.URL)
            Button("Cancel", role: .cancel) { archivePageText = "" }
            Button("Archive") {
                let value = archivePageText
                archivePageText = ""
                Task { await model.archiveWebPage(value) }
            }
        } message: {
            Text("Saves the full article text and lead image, encrypted, so it stays readable if the site goes offline.")
        }
        .alert("Delete Selected Trash Items?", isPresented: $confirmDeleteTrashSelection) {
            Button("Cancel", role: .cancel) {}
            Button("Delete Permanently", role: .destructive) {
                let entryIDs = selectedTrashEntryIDs
                let folderIDs = selectedTrashSubfolderIDs
                endTrashSelection()
                Task { await model.permanentlyDelete(entryIDs: entryIDs, folderIDs: folderIDs) }
            }
        } message: {
            Text("This permanently deletes \(trashSelectionCount) selected item\(trashSelectionCount == 1 ? "" : "s"). This cannot be undone.")
        }
        .alert(
            "Delete \(pendingPermanentDeletion?.name ?? "Item") Permanently?",
            isPresented: Binding(
                get: { pendingPermanentDeletion != nil },
                set: { if !$0 { pendingPermanentDeletion = nil } }
            )
        ) {
            Button("Cancel", role: .cancel) { pendingPermanentDeletion = nil }
            Button("Delete Permanently", role: .destructive) {
                guard let deletion = pendingPermanentDeletion else { return }
                pendingPermanentDeletion = nil
                if let folderID = selectedTrashFolderID, deletion.folderIDs.contains(folderID) { backOutOfTrashFolder() }
                Task { await model.permanentlyDelete(entryIDs: deletion.entryIDs, folderIDs: deletion.folderIDs) }
            }
        } message: {
            Text("This cannot be undone.")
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
    }

    /// The home screen's sheet/dialog stack, split out of `body` so the Swift
    /// type-checker can handle each chain independently.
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
                model.moveToTrash(folderIDs: [folder.id])
            }
        } message: {
            Text("The folder and its subfolders will be removed. Their files will move to Trash and can still be restored.")
        }

        let librarySheets = folderManagement
        .sheet(isPresented: $showSettings) {
            ContextSettingsView(model: model) {
                searchText = ""
                changeMediaFilter(.all)
                viewingFavorites = false
                viewingTrash = false
                smbController.deselect()
                endTrashSelection()
                showSettings = false
            }
            .tint(highlightColor.color)
        }
        .sheet(isPresented: $showBitcoinWalletImport) {
            BitcoinWalletImportSheet(model: model)
        }
        .sheet(isPresented: $showLinkRotReport) {
            LinkRotReportView(model: model) { url in
                safariRequest = SafariRequest(url: url)
            }
        }
        .sheet(isPresented: $showVoiceMemoRecorder) {
            VoiceMemoRecorderView(model: model)
        }
        .sheet(isPresented: $showLinkeeperImport) {
            LinkeeperImportView(model: model)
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
        .sheet(isPresented: $showMangaSourceBrowser) {
            MangaSourceBrowserView(model: model)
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
        .safeAreaInset(edge: .bottom, spacing: 8) {
            VStack(spacing: 10) {
            if let undoToastMessage {
                VaultUndoToast(
                    message: undoToastMessage,
                    undo: {
                        model.undoLastAction()
                        dismissUndoToast()
                    },
                    dismiss: dismissUndoToast
                )
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
            if !(isSelectingTrash && viewingTrash) && !isSelecting {
                HStack {
                    Spacer()
                    Menu {
                        addActions
                    } label: {
                        Image(systemName: "plus")
                            .font(.title2.weight(.semibold))
                            .frame(width: 40, height: 40)
                    }
                    .buttonStyle(.glassProminent)
                    .tint(highlightColor.color)
                    .buttonBorderShape(.circle)
                    .frame(width: 56, height: 56)
                    .contentShape(Rectangle())
                    .accessibilityLabel("Add")
                }
                .padding(.horizontal, 16)
            }
            }
        }
        .onChange(of: model.undoToastRevision) { _, _ in presentUndoToast() }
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
        let editAction: (() -> Void)? = model.selectedFolderID == nil || viewingFavorites || viewingFolderFavorites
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
        return StableOptionsMenuButton(
            state: VaultOptionsMenuState(
                canSelect: viewingTrash ? !isTrashSelectAllDisabled : (!filteredEntries.isEmpty || !shelfFolders.isEmpty),
                viewMode: viewMode,
                gridColumnCount: gridColumnCount,
                sortOrder: sortOrder,
                grouping: grouping,
                mediaFilter: mediaFilter,
                hasCreateFolder: createFolderAction != nil,
                hasEditFolder: editAction != nil,
                hasOrganizeInput: organizeInputAction != nil,
                hasRefreshSMB: refreshAction != nil,
                duplicateCount: model.duplicateReviewCount,
                deadLinkCount: model.unreachableLinkCount
            ),
            actions: VaultOptionsMenuActions(
                select: selectItems,
                setViewMode: changeViewMode,
                setGridColumnCount: { count in
                    gridColumnCount = count
                    changeViewMode(.grid)
                },
                setSortOrder: changeSortOrder,
                setGrouping: changeGrouping,
                setMediaFilter: changeMediaFilter,
                createFolder: createFolderAction,
                editFolder: editAction,
                downloadFolder: downloadCurrentFolder,
                processInput: processInputQueue,
                organizeInput: organizeInputAction,
                reviewLargeFiles: reviewLargeFiles,
                refreshSMB: refreshAction,
                reviewDuplicates: { showDuplicateReview = true },
                reviewDeadLinks: { showLinkRotReport = true },
                openSettings: { showSettings = true },
                openActivity: {
                    showStatusTooltip = false
                    showOperationsLog = true
                },
                lockStorage: model.lock
            )
        )
    }

    private func changeMediaFilter(_ filter: StorageMediaFilter) {
        updateScopePreferences { $0.mediaFilter = filter.rawValue }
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

    private func dismissProtectedViewers() {
        var entries: [VaultEntry] = []
        if let imagePreview { entries += imagePreview.entries }
        if let mediaPlayback { entries.append(mediaPlayback.entry) }
        if let pdfReader { entries.append(pdfReader.entry) }
        if let comicReader { entries.append(comicReader.entry) }
        if let epubReader { entries.append(epubReader.entry) }
        if let bitcoinWallet { entries.append(bitcoinWallet.entry) }
        if let webPageArchive { entries.append(webPageArchive.entry) }
        let inFolder = model.selectedFolderID.flatMap { model.folder(withID: $0) }.map { model.folderIsInHiddenHierarchy($0) } ?? false
        guard inFolder || entries.contains(where: model.entryIsInProtectedFolder) else { return }
        imagePreview = nil
        mediaPlayback = nil
        pdfReader = nil
        comicReader = nil
        epubReader = nil
        bitcoinWallet = nil
        webPageArchive = nil
        viewedMediaID = nil
        model.goHome()
    }

    private func hideHiddenFolders() {
        if let folderID = model.selectedFolderID, let folder = model.folder(withID: folderID), model.folderIsInHiddenHierarchy(folder) {
            model.goHome()
            changeMediaFilter(.all)
            viewingFavorites = false
            viewingTrash = false
            smbController.deselect()
            endSelection()
        }
        showHiddenFolders = false
    }

    private func toggleHiddenFolderVisibility() {
        guard !showHiddenFolders, hiddenFolderAuthenticationID == nil else { return }
        let requestID = UUID()
        hiddenFolderAuthenticationID = requestID
        Task {
            let authenticated = await VaultBiometrics.authenticateHiddenFolders()
            guard hiddenFolderAuthenticationID == requestID else { return }
            hiddenFolderAuthenticationID = nil
            if authenticated { showHiddenFolders = true }
        }
    }


    @ViewBuilder
    private var allDashboardContent: some View {
        // Capture these projections once per body pass. In a large vault the
        // combined dashboard sort should not be repeated for the empty-state
        // check, the section check, and the eventual ForEach.
        let dashboardItems = allDashboardItems
        if dashboardItems.isEmpty {
            ContentUnavailableView {
                Label("Storage Is Empty", systemImage: "photo.on.rectangle.angled")
            } description: {
                Text("Add photos, videos, links, documents, or a Bitcoin wallet. They are saved locally first, then synced to iCloud.")
            } actions: {
                Menu { addActions } label: { Label("Add Items", systemImage: "plus") }
                    .buttonStyle(.glassProminent)
            }
            .padding(.top, 80)
        } else {
            LazyVStack(alignment: .leading, spacing: 28) {
                if !dashboardItems.isEmpty {
                    allDashboardItemsContent(dashboardItems)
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
                            .vaultItemContextMenu(entryContextMenu(entry))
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
    private var recentsCombinedContent: some View {
        let items = recentDashboardItems
        if items.isEmpty {
            ContentUnavailableView("No Recents", systemImage: "clock", description: Text("Items you open appear here."))
                .padding(.top, 80)
        } else {
            recentItemsView(items)
                .padding(.top, 12)
        }
    }

    @ViewBuilder
    private func recentItemsView(_ items: [RecentDashboardItem]) -> some View {
        if viewMode == .grid {
            LazyVGrid(columns: columns, spacing: 14) {
                ForEach(items) { item in
                    switch item {
                    case .entry(let entry):
                        gridEntry(entry)
                    case .manga(let folder):
                        MangaShelfGridCell(model: model, folder: folder) { resumeManga(folder) }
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
            .scrollTargetLayout()
            .accessibilityIdentifier("RecentItems")
            .padding(.horizontal, 12)
            .padding(.top, 14)
        } else {
            LazyVStack(spacing: 0) {
                ForEach(items) { item in
                    switch item {
                    case .entry(let entry):
                        listEntry(entry) { removeFromRecent(item) }
                            .accessibilityIdentifier("RecentEntry-\(entry.id.uuidString)")
                    case .manga(let folder):
                        MangaShelfRow(model: model, folder: folder) { resumeManga(folder) }
                            .accessibilityIdentifier("RecentManga-\(folder.id.uuidString)")
                            .contextMenu {
                                mangaFolderContextMenu(folder)
                                Divider()
                                Button { removeFromRecent(item) } label: {
                                    Label("Remove from Recent", systemImage: "clock.badge.xmark")
                                }
                            }
                        Divider().padding(.leading, 76)
                    }
                }
            }
            .accessibilityIdentifier("RecentItems")
            .padding(.horizontal)
            .padding(.top, 4)
        }
    }

    @ViewBuilder
    private var favoritesCombinedContent: some View {
        if shelfFolders.isEmpty && filteredEntries.isEmpty {
        ContentUnavailableView(
            "No Favorites",
            systemImage: "star",
            description: Text(viewingFolderFavorites
                ? "Items you favorite in this folder appear here."
                : "Favorite folders and items appear here.")
        )
            .padding(.top, 80)
        } else {
            LazyVStack(alignment: .leading, spacing: 18) {
                if !shelfFolders.isEmpty {
                    mangaShelfContent
                }
                if !filteredEntries.isEmpty {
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

    /// Folders directly under the trashed folder currently being browsed, or
    /// (when browsing the trash root) trashed folders whose parent isn't
    /// itself trashed — so a series and its subfolders aren't both listed
    /// at the top level.
    private var currentTrashFolders: [VaultFolder] {
        let trashed = model.trashedFolders
        let trashedIDs = Set(trashed.map(\.id))
        let scoped: [VaultFolder]
        if let selectedTrashFolderID {
            scoped = trashed.filter { $0.parentID == selectedTrashFolderID }
        } else {
            scoped = trashed.filter { folder in
                guard let parentID = folder.parentID else { return true }
                return !trashedIDs.contains(parentID)
            }
        }
        return scoped.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// Trashed entries belonging to the folder currently being browsed. At
    /// the trash root this also surfaces entries individually moved to
    /// Trash whose folder is still live (not itself trashed), since those
    /// won't appear under any trashed-folder tile.
    private var currentTrashEntries: [VaultEntry] {
        if let selectedTrashFolderID {
            return model.trashedEntries.filter { $0.folderID == selectedTrashFolderID }
        }
        let trashedFolderIDs = Set(model.trashedFolders.map(\.id))
        return model.trashedEntries.filter { entry in
            guard let folderID = entry.folderID else { return true }
            return !trashedFolderIDs.contains(folderID)
        }
    }

    private var selectedTrashFolder: VaultFolder? {
        guard let selectedTrashFolderID else { return nil }
        return model.trashedFolders.first { $0.id == selectedTrashFolderID }
    }

    private var trashNavigationTitle: String { selectedTrashFolder?.name ?? "Trash" }

    private var libraryNavigationTitle: String {
        if let albumTitle = bunkrLocation?.albumTitle { return albumTitle }
        if viewingTwitter { return "Twitter" }
        if isBrowsingSMB { return smbController.currentTitle }
        if viewingTrash { return trashNavigationTitle }
        if viewingFavorites || viewingFolderFavorites { return "Favorites" }
        return model.currentFolderName ?? "Browse"
    }

    private func openTrashFolder(_ folder: VaultFolder) {
        if isSelectingTrash {
            toggleTrashFolder(folder)
        } else {
            selectedTrashFolderID = folder.id
        }
    }


    private func backOutOfTrashFolder() {
        guard let parentID = selectedTrashFolder?.parentID,
              model.trashedFolders.contains(where: { $0.id == parentID }) else {
            selectedTrashFolderID = nil
            return
        }
        selectedTrashFolderID = parentID
    }

    @ViewBuilder
    private var trashContent: some View {
        if currentTrashFolders.isEmpty && currentTrashEntries.isEmpty {
            ContentUnavailableView(
                selectedTrashFolder == nil ? "Trash Is Empty" : "\(trashNavigationTitle) Is Empty",
                systemImage: "trash",
                description: Text("Deleted items can be restored or permanently removed here.")
            )
            .padding(.top, 80)
        } else {
            LazyVStack(alignment: .leading, spacing: 18) {
                if let selectedTrashFolder, !isSelectingTrash {
                    Button(action: backOutOfTrashFolder) {
                        Label("Back", systemImage: "chevron.left")
                    }
                    .padding(.horizontal, 16)
                    entrySectionHeader(selectedTrashFolder.name, icon: selectedTrashFolder.displayIconName)
                        .padding(.horizontal, 16)
                }
                if !currentTrashFolders.isEmpty {
                    trashFolderContent
                }
                if !currentTrashEntries.isEmpty {
                    trashEntryContent
                }
            }
        }
    }

    @ViewBuilder
    private var trashFolderContent: some View {
        if viewMode == .grid {
            LazyVGrid(columns: columns, spacing: 14) {
                ForEach(currentTrashFolders) { folder in
                    MangaShelfGridCell(model: model, folder: folder, open: { openTrashFolder(folder) }, isSelected: selectedTrashSubfolderIDs.contains(folder.id), isSelecting: isSelectingTrash)
                        .contextMenu { trashedFolderContextMenu(folder) }
                        .id(folder.id)
                }
            }
            .padding(.horizontal, 12)
            .padding(.top, 12)
        } else {
            LazyVStack(spacing: 0) {
                ForEach(currentTrashFolders) { folder in
                    MangaShelfRow(model: model, folder: folder, open: { openTrashFolder(folder) }, isSelected: selectedTrashSubfolderIDs.contains(folder.id), isSelecting: isSelectingTrash)
                        .contextMenu { trashedFolderContextMenu(folder) }
                        .id(folder.id)
                    Divider().padding(.leading, 76)
                }
            }
            .padding(.horizontal)
            .padding(.top, 12)
        }
    }

    @ViewBuilder
    private var trashEntryContent: some View {
        if viewMode == .grid {
            LazyVGrid(columns: columns, spacing: 14) {
                ForEach(currentTrashEntries) { trashGridEntry($0) }
            }
            .padding(.horizontal, 12)
            .padding(.top, 12)
        } else {
            LazyVStack(spacing: 0) {
                ForEach(currentTrashEntries) { trashListEntry($0) }
            }
            .padding(.horizontal)
            .padding(.top, 12)
        }
    }

    private func trashGridEntry(_ entry: VaultEntry) -> some View {
        VaultGridCell(model: model, syncState: model.entryTransferState.entrySyncState, entry: entry, isSelected: selectedTrashEntryIDs.contains(entry.id), isSelecting: isSelectingTrash) { activateTrashEntry(entry) }
            .vaultItemContextMenu(isSelecting: isSelectingTrash, menu: { entryContextMenu(entry, trashed: true) }) {
                trashSelectionContextMenu(for: entry)
            }
            .id(entry.id)
    }

    private func trashListEntry(_ entry: VaultEntry) -> some View {
        VStack(spacing: 0) {
            VaultListRow(model: model, syncState: model.entryTransferState.entrySyncState, entry: entry, isSelected: selectedTrashEntryIDs.contains(entry.id), isSelecting: isSelectingTrash) { activateTrashEntry(entry) }
                .vaultItemContextMenu(isSelecting: isSelectingTrash, menu: { entryContextMenu(entry, trashed: true) }) {
                    trashSelectionContextMenu(for: entry)
                }
                .background(VaultSelectionMarker(id: entry.id))
                .id(entry.id)
            Divider().padding(.leading, 76)
        }
    }

    private func trashedFolderContextMenu(_ folder: VaultFolder) -> some View {
        let entryCount = model.trashedEntries.filter { $0.folderID == folder.id }.count
        return Group {
            Section {
                Label(folder.name, systemImage: folder.displayIconName)
                Label("\(entryCount) item\(entryCount == 1 ? "" : "s")", systemImage: "books.vertical")
            }
            Section {
                if !isSelectingTrash {
                    Button {
                        withAnimation(.snappy) {
                            beginTrashSelection()
                            selectedTrashSubfolderIDs.insert(folder.id)
                        }
                    } label: {
                        Label("Select", systemImage: "checkmark.circle")
                    }
                }
                Button { model.restoreFromTrash(folderIDs: [folder.id]) } label: {
                    Label("Restore", systemImage: "arrow.uturn.backward")
                }
                Button(role: .destructive) {
                    pendingPermanentDeletion = PendingPermanentDeletion(name: folder.name, entryIDs: [], folderIDs: [folder.id])
                } label: {
                    Label("Delete Permanently", systemImage: "trash.slash")
                }
            }
        }
    }

    @ViewBuilder
    private var entryContent: some View {
        if viewMode == .grid { gridEntryContent } else { listEntryContent }
    }

    /// Whether the current folder has any live favorites. Drives the
    /// auto-exit when the last favorite inside a folder is removed while
    /// browsing that folder's favorites.
    private var folderFavoritesAvailable: Bool {
        guard let folderID = model.selectedFolderID else { return false }
        let favorites = model.indexedFavoriteEntries
        guard !favorites.isEmpty else { return false }
        let scope = model.favoriteScopeFolderIDs(for: folderID)
        return favorites.contains {
            $0.folderID.map(scope.contains) == true && mediaFilter.matches($0)
        }
    }

    private var favoritesAvailableInScope: Bool {
        if model.selectedFolderID != nil { return folderFavoritesAvailable }
        return model.indexedFavoriteEntries.contains {
            favoriteIsVisible($0) && mediaFilter.matches($0)
        }
    }

    private var gridEntryContent: some View {
        LazyVGrid(columns: columns, spacing: 14) {
            if !entryGroups.isEmpty {
                ForEach(entryGroups) { group in
                    Section { ForEach(group.entries) { gridEntry($0) } } header: {
                        entrySectionHeader(group.title, icon: groupingIcon)
                    }
                }
            } else { ForEach(orderedEntries) { gridEntry($0) } }
        }
        .scrollTargetLayout()
        .accessibilityIdentifier("StorageGrid")
        .padding(.horizontal, 12).padding(.top, 14)
    }

    private var listEntryContent: some View {
        LazyVStack(spacing: 0) {
            if !entryGroups.isEmpty {
                ForEach(entryGroups) { group in
                    entrySectionHeader(group.title, icon: groupingIcon)
                    ForEach(group.entries) { listEntry($0) }
                }
            } else { ForEach(orderedEntries) { listEntry($0) } }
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
        case .none, .folder: "folder"
        case .date: "calendar"
        case .type: "doc.on.doc"
        case .name: "textformat"
        case .size: "internaldrive"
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

    private func markOpened(_ entry: VaultEntry) {
        recordRecent(entry)
        model.noteEntryAccessed(entry.id)
        model.flushAccessJournal()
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
            .background(VaultSelectionMarker(id: entry.id))
            .id(entry.id)
    }

    private func listEntry(_ entry: VaultEntry, removeFromRecent: (() -> Void)? = nil) -> some View {
        VStack(spacing: 0) {
            let row = VaultListRow(model: model, syncState: model.entryTransferState.entrySyncState, entry: entry, isSelected: selectedIDs.contains(entry.id), isSelecting: isSelecting) { activate(entry) }
                .modifier(SelectedEntryDragModifier(
                    payload: batchDragPayload(anchor: entry),
                    entry: entry,
                    count: selectedIDs.count,
                    isEnabled: isSelecting && selectedIDs.contains(entry.id) && lastSelectedID == entry.id
                ))
            if let removeFromRecent {
                row
                    .vaultItemContextMenu(isSelecting: isSelecting, menu: { entryContextMenu(entry, removeFromRecent: removeFromRecent) }) {
                        selectionContextMenu(for: entry)
                    }
                    .id(entry.id)
            } else {
                row
                    .background(VaultSelectionMarker(id: entry.id))
                    .id(entry.id)
            }
            Divider().padding(.leading, 76)
        }
    }

    /// Menu for a library cell resolved by `VaultEntryContextMenuRegion`.
    private func entryMenu(for id: UUID) -> UIMenu? {
        guard !isSelecting, !viewingTrash, let entry = model.entry(withID: id) else { return nil }
        return entryContextMenu(entry)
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
            withAnimation(.snappy) {
                model.openFolder(folder)
                changeMediaFilter(.all)
            }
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
        Section {
            Button(role: .destructive) { folderPendingDeletion = folder } label: {
                Label("Delete Series", systemImage: "trash")
            }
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
        guard PHAsset.fetchAssets(withLocalIdentifiers: identifiers, options: nil).count > 0 else { return }
        do {
            try await Self.deleteAssetsFromPhotoLibrary(identifiers)
            model.statusMessage = "Imported and moved originals to Recently Deleted."
        } catch {
            model.statusMessage = "Imported successfully. Originals were kept: \(error.localizedDescription)"
        }
    }

    /// Same main-actor trap as saving a page: the change block runs on the
    /// Photos transaction queue, so it must not inherit this view's isolation.
    private nonisolated static func deleteAssetsFromPhotoLibrary(_ identifiers: [String]) async throws {
        try await PHPhotoLibrary.shared().performChanges {
            PHAssetChangeRequest.deleteAssets(
                PHAsset.fetchAssets(withLocalIdentifiers: identifiers, options: nil)
            )
        }
    }

    @ViewBuilder
    private var addActions: some View {
        Group {
            Menu {
                Button { showNewFolderPrompt = true } label: {
                    Label("Folder", systemImage: "folder.badge.plus")
                }
                Button { noteEditor = SecureNoteEditorRequest(entry: nil, document: VaultNoteService.emptyDocument()) } label: {
                    Label("Note", systemImage: "note.text.badge.plus")
                }
                Button { showVoiceMemoRecorder = true } label: {
                    Label("Voice Memo", systemImage: "mic.circle")
                }
            } label: {
                Label("New", systemImage: "plus.circle")
            }
            Menu {
                Button { showPhotoPicker = true } label: {
                    Label("Photos or Videos", systemImage: "photo.badge.plus")
                }
                Button { isImportingDocuments = true } label: {
                    Label("Files", systemImage: "doc.badge.plus")
                }
                Button { showSaveLink = true } label: {
                    Label("Link", systemImage: "link.badge.plus")
                }
                Button { showArchiveWebPage = true } label: {
                    Label("Archive Web Page", systemImage: "doc.richtext")
                }
                Button { showLinkeeperImport = true } label: {
                    Label("Links from Markdown File", systemImage: "square.and.arrow.down")
                }
                Button { isImportingMangaFolder = true } label: {
                    Label("Manga Folder", systemImage: "books.vertical.fill")
                }
                Button { showBitcoinWalletImport = true } label: {
                    Label("Wallet or Address", systemImage: "bitcoinsign.circle")
                }
            } label: {
                Label("Add", systemImage: "tray.and.arrow.down")
            }
            Divider()
            Button { showMangaSourceBrowser = true } label: {
                Label("Browse Manga Sources", systemImage: "globe")
            }
            Button { showNewSMBMount = true } label: {
                Label("Connect SMB Folder", systemImage: "network")
            }
        }
    }

    private var mediaFilterTitle: String {
        switch mediaFilter {
        case .all: "Items"
        case .images: "Images"
        case .videos: "Videos"
        case .links: "Links"
        case .documents: "Documents"
        case .wallets: "Wallets"
        case .audio: "Audio"
        case .notes: "Notes"
        }
    }

    private var mediaFilterIcon: String {
        switch mediaFilter {
        case .all: "square.grid.2x2"
        case .images: "photo"
        case .videos: "video"
        case .links: "link"
        case .documents: "doc"
        case .wallets: "bitcoinsign.circle"
        case .audio: "waveform"
        case .notes: "note.text"
        }
    }

    /// `photoSiblings` is the collection the photo viewer's swipe gallery is
    /// built from. It defaults to `filteredEntries` (the live library scope),
    /// but a caller browsing a separate collection — Trash, which isn't part
    /// of `filteredEntries` — must pass its own so the tapped photo is
    /// actually found instead of the viewer falling back to the first photo
    /// in an unrelated set.
    private func socialPostRequest(_ entry: VaultEntry, archiveURL: URL? = nil) -> SocialPostArchiveRequest {
        SocialPostArchiveRequest(
            entry: entry,
            archiveURL: archiveURL,
            onMove: {
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(450))
                    moveItemsRequest = MoveItemsRequest(entryIDs: [entry.id], sourceFolderID: entry.folderID, endsSelectionAfterMove: false)
                }
            },
            onDetails: {
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(450))
                    contextDetailsEntry = entry
                }
            }
        )
    }

    private func openEntry(_ entry: VaultEntry, photoSiblings: [VaultEntry]? = nil) {
        let openingID = openingSelection.begin()
        markOpened(entry)
        model.indexEntryOnDeviceIfNeeded(entry)
        if entry.isSocialPostArchive {
            guard claimOpening(openingID) else { return }
            socialPostArchive = socialPostRequest(entry)
            return
        }
        if entry.isBitcoinWallet {
            Task {
                guard let url = await model.previewURL(for: entry),
                      let document = try? BitcoinWalletService.loadDocument(at: url) else { return }
                guard claimOpening(openingID) else { return }
                bitcoinWallet = BitcoinWalletRequest(entry: entry, document: document)
            }
            return
        }
        if entry.isSecureNote {
            Task {
                guard let url = await model.previewURL(for: entry),
                      let document = try? VaultNoteService.loadDocument(at: url) else { return }
                guard claimOpening(openingID) else { return }
                noteEditor = SecureNoteEditorRequest(entry: entry, document: document)
            }
            return
        }
        if entry.isMarkdownFile {
            Task {
                guard let url = await model.previewURL(for: entry),
                      let data = try? Data(contentsOf: url) else { return }
                let text = String(decoding: data, as: UTF8.self)
                guard claimOpening(openingID) else { return }
                noteEditor = markdownFileRequest(entry, text: text)
            }
            return
        }
        if entry.isWebPageArchive {
            Task {
                guard let url = await model.previewURL(for: entry),
                      let page = try? WebPageArchiveService.loadPage(at: url) else { return }
                guard claimOpening(openingID) else { return }
                webPageArchive = WebPageArchiveRequest(entry: entry, page: page)
            }
            return
        }
        if entry.kind == .photo || entry.kind == .video {
            let media = (photoSiblings ?? orderedEntries).filter { $0.kind == .photo || $0.kind == .video }
            guard claimOpening(openingID) else { return }
            imagePreview = ImagePreviewRequest(initialID: entry.id, entries: media)
            return
        }
        if entry.kind == .audio || entry.contentType.conforms(to: .audio) {
            guard claimOpening(openingID) else { return }
            mediaPlayback = MediaPlaybackRequest(entry: entry)
            return
        }
        if entry.kind == .link {
            Task {
                guard let fileURL = await model.previewURL(for: entry),
                      let value = try? String(contentsOf: fileURL, encoding: .utf8),
                      let url = URL(string: value.trimmingCharacters(in: .whitespacesAndNewlines)) else { return }
                if BunkrMediaService.isBunkrURL(url) {
                    guard claimOpening(openingID) else { return }
                    openBunkrAlbum(entry: entry, url: url)
                } else if PixeldrainMediaService.isPixeldrainListURL(url) {
                    guard claimOpening(openingID) else { return }
                    openBunkrAlbum(entry: entry, url: url)
                } else if model.isArchivableSocialLink(url) || entry.isArchivableSocialPost {
                    // Full X archives load the post in a hidden web page; show a live preview now and archive behind it.
                    if let statusID = TweetMetadataService.statusID(in: url) {
                        isOpeningLinkPost = true
                        let metadata = await TweetMetadataService.fetch(for: url)
                        isOpeningLinkPost = false
                        if let metadata, !metadata.media.isEmpty || !metadata.text.isEmpty {
                            guard claimOpening(openingID) else { return }
                            let post = XWebPost(id: statusID, author: metadata.author, handle: metadata.handle ?? "i",
                                text: metadata.text, avatar: metadata.avatarURL, date: nil,
                                media: metadata.media.map {
                                    XWebPost.Media(kind: $0.kind.rawValue, url: $0.url, thumbnail: $0.thumbnailURL,
                                                   width: $0.width, height: $0.height)
                                })
                            var request = socialPostRequest(entry)
                            request.remotePost = post
                            request.archivePreview = { await model.archiveLinkOnDemand(entry)?.isSocialPostArchive == true }
                            socialPostArchive = request
                            Task { _ = await model.archiveLinkOnDemand(entry) }
                            return
                        }
                    }
                    isOpeningLinkPost = true
                    defer { isOpeningLinkPost = false }
                    if let updated = await model.archiveLinkOnDemand(entry),
                       updated.isSocialPostArchive,
                       let archiveURL = await model.previewURL(for: updated) {
                        guard claimOpening(openingID) else { return }
                        socialPostArchive = socialPostRequest(updated, archiveURL: archiveURL)
                        model.statusMessage = "Archived post."
                    } else {
                        guard claimOpening(openingID) else { return }
                        socialPostArchive = socialPostRequest(entry)
                    }
                } else {
                    if !entry.isWebPageArchive {
                        Task(priority: .utility) { _ = await model.archiveFullPage(for: entry, quiet: true) }
                    }
                    guard claimOpening(openingID) else { return }
                    safariRequest = SafariRequest(url: url)
                }
            }
            return
        }
        let fileExtension = URL(fileURLWithPath: entry.originalName).pathExtension.lowercased()
        if entry.contentType.conforms(to: .pdf) || entry.kind == .comic || entry.kind == .ebook || fileExtension == "cbz" || fileExtension == "epub" {
            Task {
                guard let url = await model.previewURL(for: entry) else { return }
                // Re-inspecting the archive rescans its whole ZIP directory and
                // rewrites the entire encrypted manifest. Only pay that cost once,
                // right after import, when metadata hasn't been captured yet.
                let refreshedEntry = (entry.kind == .comic && entry.pageCount == nil)
                    ? await model.refreshComicMetadata(for: entry, archiveURL: url)
                    : entry
                guard claimOpening(openingID) else { return }
                let request = ReaderRequest(entry: refreshedEntry, url: url)
                if entry.contentType.conforms(to: .pdf) { pdfReader = request }
                else if entry.kind == .comic || fileExtension == "cbz" { comicReader = request }
                else { epubReader = request }
            }
            return
        }
        Task {
            guard let url = await model.previewURL(for: entry) else { return }
            guard claimOpening(openingID) else { return }
            previewURL = url
        }
    }
    private func markdownFileRequest(_ entry: VaultEntry, text: String) -> SecureNoteEditorRequest {
        let heading = text.split(separator: "\n", maxSplits: 40, omittingEmptySubsequences: true)
            .first { $0.hasPrefix("# ") }
            .map { $0.dropFirst(2).trimmingCharacters(in: .whitespaces) }
        let name = URL(fileURLWithPath: entry.originalName).deletingPathExtension().lastPathComponent
        let title = heading ?? entry.linkTitle ?? name
        let date = entry.capturedAt ?? entry.importedAt
        let document = NoteDocument(version: VaultNoteService.documentVersion, title: title, body: text, createdAt: date, updatedAt: date)
        return SecureNoteEditorRequest(entry: entry, document: document, isMarkdownFile: true)
    }

    private func claimOpening(_ id: UUID) -> Bool {
        guard model.isUnlocked else { return false }
        return openingSelection.claim(id)
    }

    private func beginRangeSelection(_ id: UUID) -> Bool {
        guard isSelecting, id != lastSelectedID else { return false }
        let order = (entryGroups.isEmpty ? orderedEntries : entryGroups.flatMap(\.entries)).map(\.id)
        guard order.contains(id) else { return false }
        dragSelectionRange = VaultSelectionRange(order: order, anchor: id, original: selectedIDs)
        updateRangeSelection(id)
        return true
    }

    private func updateRangeSelection(_ id: UUID) {
        guard let range = dragSelectionRange else { return }
        selectedIDs = range.selection(through: id)
    }

    private func finishRangeSelection() {
        guard let range = dragSelectionRange else { return }
        lastSelectedID = range.order.last(where: selectedIDs.contains)
        dragSelectionRange = nil
    }

    private func beginSelection() {
        selectionOrder = filteredEntries.map(\.id)
        selectedIDs.removeAll()
        lastSelectedID = nil
        isSelecting = true
    }
    private func beginSelection(with entry: VaultEntry) {
        guard !viewingTrash else {
            beginTrashSelection(with: entry)
            return
        }
        withAnimation(.snappy) {
            beginSelection()
            selectedIDs.insert(entry.id)
            lastSelectedID = entry.id
        }
    }
    private func beginTrashSelection(with entry: VaultEntry) {
        withAnimation(.snappy) {
            beginTrashSelection()
            selectedTrashEntryIDs.insert(entry.id)
        }
    }
    private func canBeginSelection(with entry: VaultEntry, trashed: Bool) -> Bool {
        if trashed { return viewingTrash && !isSelectingTrash }
        return !isSelecting && !viewingTrash && !isBrowsingSMB
            && filteredEntries.contains(where: { $0.id == entry.id })
    }
    private func beginTrashSelection() {
        selectedTrashEntryIDs.removeAll()
        selectedTrashSubfolderIDs.removeAll()
        isSelectingTrash = true
    }
    private func toggleTrashSelectAll() {
        if allTrashVisibleSelected {
            selectedTrashEntryIDs.removeAll()
            selectedTrashSubfolderIDs.removeAll()
        } else {
            selectedTrashEntryIDs = Set(currentTrashEntries.map(\.id))
            selectedTrashSubfolderIDs = Set(currentTrashFolders.map(\.id))
        }
    }
    private func endTrashSelection() {
        isSelectingTrash = false
        selectedTrashEntryIDs.removeAll()
        selectedTrashSubfolderIDs.removeAll()
        confirmDeleteTrashSelection = false
    }
    private func activateTrashEntry(_ entry: VaultEntry) {
        if isSelectingTrash {
            if selectedTrashEntryIDs.contains(entry.id) {
                selectedTrashEntryIDs.remove(entry.id)
            } else {
                selectedTrashEntryIDs.insert(entry.id)
            }
        } else {
            openEntry(entry, photoSiblings: currentTrashEntries)
        }
    }
    private func toggleTrashFolder(_ folder: VaultFolder) {
        if selectedTrashSubfolderIDs.contains(folder.id) {
            selectedTrashSubfolderIDs.remove(folder.id)
        } else {
            selectedTrashSubfolderIDs.insert(folder.id)
        }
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
        requestedFilterKey = nil
        dragSelectionRange = nil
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
        // Only the last selected cell can start a drag; every other cell's
        // payload is unused, so skip filtering the whole selection for it.
        guard isSelecting, lastSelectedID == anchor.id, selectedIDs.contains(anchor.id) else {
            return VaultEntryDragPayload(entryIDs: [anchor.id], sourceFolderID: model.selectedFolderID)
        }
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
            moveSelectionToTrash()
        } label: {
            Label("Move Selected to Trash", systemImage: "trash")
        }
    }

    @ViewBuilder
    private func selectionContextMenu(for entry: VaultEntry) -> some View {
        let isSelected = selectedIDs.contains(entry.id)
        Button { activate(entry) } label: {
            Label(isSelected ? "Deselect" : "Select", systemImage: isSelected ? "circle" : "checkmark.circle")
        }
        if isSelected {
            Divider()
            selectionManagementActions
        }
    }

    @ViewBuilder
    private func trashSelectionContextMenu(for entry: VaultEntry) -> some View {
        let isSelected = selectedTrashEntryIDs.contains(entry.id)
        Button { activateTrashEntry(entry) } label: {
            Label(isSelected ? "Deselect" : "Select", systemImage: isSelected ? "circle" : "checkmark.circle")
        }
        if isSelected {
            Divider()
            Button {
                model.restoreFromTrash(entryIDs: selectedTrashEntryIDs, folderIDs: selectedTrashSubfolderIDs)
                endTrashSelection()
            } label: {
                Label("Restore Selected (\(trashSelectionCount))", systemImage: "arrow.uturn.backward")
            }
            Button(role: .destructive) { confirmDeleteTrashSelection = true } label: {
                Label("Delete Selected Permanently", systemImage: "trash.slash")
            }
        }
    }

    private func moveSelectionToTrash() {
        let ids = selectedIDs
        guard !ids.isEmpty else { return }
        model.moveToTrash(entryIDs: ids)
        withAnimation(.snappy) { endSelection() }
    }

    private func presentUndoToast() {
        guard model.undoLabel != nil else { return }
        undoToastTask?.cancel()
        withAnimation(.snappy) { undoToastMessage = model.statusMessage ?? "Done." }
        undoToastTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.25)) { undoToastMessage = nil }
        }
    }

    private func dismissUndoToast() {
        undoToastTask?.cancel()
        withAnimation(.easeOut(duration: 0.2)) { undoToastMessage = nil }
    }

    private func entryContextMenu(
        _ entry: VaultEntry,
        removeFromRecent: (() -> Void)? = nil,
        trashed: Bool = false
    ) -> UIMenu {
        let canMove = !trashed && (entry.folderID != nil || !moveDestinations(sourceFolderID: entry.folderID).isEmpty)
        let isHidden = model.entryIsInHiddenFolder(entry)
        return StableVaultEntryContextMenu(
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
            removeDownload: { model.setPinnedLocally(false, for: entry) },
            downloadResolvedVideo: { Task { await model.downloadResolvedVideo(for: entry) } },
            archiveFullPage: (entry.kind == .link && !entry.isWebPageArchive && !entry.isArchivableSocialPost) ? { Task { await model.archiveFullPage(for: entry) } } : nil,
            retryArchive: (entry.isSocialPostArchive || entry.isArchivableSocialPost) ? { Task { await model.retrySocialPostArchive(entry) } } : nil,
            compress: { choice in Task { await model.recompressVideos(ids: [entry.id], choice: choice) } },
            move: {
                moveItemsRequest = MoveItemsRequest(
                    entryIDs: [entry.id],
                    sourceFolderID: entry.folderID,
                    endsSelectionAfterMove: false
                )
            },
            moveToTrash: trashed ? nil : { model.moveToTrash(entryIDs: [entry.id]) },
            select: canBeginSelection(with: entry, trashed: trashed) ? { beginSelection(with: entry) } : nil,
            restore: trashed ? { model.restoreFromTrash(entryIDs: [entry.id]) } : nil,
            deletePermanently: trashed ? { pendingPermanentDeletion = PendingPermanentDeletion(name: entry.originalName, entryIDs: [entry.id], folderIDs: []) } : nil,
            removeFromRecent: removeFromRecent
        )
        .makeMenu()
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
        if entry.isBitcoinWallet {
            model.errorMessage = "Bitcoin wallet seeds stay in the vault and cannot be shared."
            return
        }
        Task { if let url = await model.previewURL(for: entry) { contextShareItem = ViewerShareItem(url: url) } }
    }

    private func downloadContextEntry(_ entry: VaultEntry) {
        model.setPinnedLocally(true, for: entry)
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
    var title: String? = nil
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
            .navigationTitle(title ?? "Move \(itemCount) Item\(itemCount == 1 ? "" : "s")")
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

private struct FolderSymbolPicker: View {
    @Binding var iconName: String
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    private static let symbols: [String] = {
        guard let url = Bundle.main.url(forResource: "FolderSymbols", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let names = try? JSONDecoder().decode([String].self, from: data) else {
            return VaultFolder.iconChoices
        }
        return names.filter { UIImage(systemName: $0) != nil }
    }()

    private var filteredSymbols: [String] {
        let terms = query.lowercased().split(whereSeparator: { $0.isWhitespace || $0 == "." })
        return Self.symbols.filter { symbol in terms.allSatisfy { symbol.contains($0) } }
    }

    var body: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 52), spacing: 12)], spacing: 12) {
                ForEach(filteredSymbols, id: \.self) { symbol in
                    Button {
                        iconName = symbol
                        dismiss()
                    } label: {
                        Image(systemName: symbol)
                            .font(.title2)
                            .frame(maxWidth: .infinity)
                            .frame(height: 52)
                            .foregroundStyle(iconName == symbol ? Color.white : Color.primary)
                            .background(iconName == symbol ? Color.accentColor : Color(.secondarySystemFill), in: RoundedRectangle(cornerRadius: 12))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(symbol.replacingOccurrences(of: ".", with: " "))
                    .accessibilityAddTraits(iconName == symbol ? .isSelected : [])
                }
            }
            .padding()
        }
        .overlay {
            if filteredSymbols.isEmpty {
                ContentUnavailableView.search(text: query)
            }
        }
        .searchable(text: $query, prompt: "Search symbols")
        .navigationTitle("Folder Icons")
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct FolderOrderItem: Identifiable {
    let id: String
    let name: String
    let icon: String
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
                    NavigationLink {
                        FolderSymbolPicker(iconName: $iconName)
                    } label: {
                        Label("Choose Icon", systemImage: iconName)
                    }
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

private struct VaultOptionsMenuState: Equatable, Sendable {
    let canSelect: Bool
    let viewMode: StorageViewMode
    let gridColumnCount: Int
    let sortOrder: StorageSortOrder
    let grouping: StorageGrouping
    let mediaFilter: StorageMediaFilter
    let hasCreateFolder: Bool
    let hasEditFolder: Bool
    let hasOrganizeInput: Bool
    let hasRefreshSMB: Bool
    let duplicateCount: Int
    let deadLinkCount: Int
}

private struct VaultOptionsMenuActions {
    let select: () -> Void
    let setViewMode: (StorageViewMode) -> Void
    let setGridColumnCount: (Int) -> Void
    let setSortOrder: (StorageSortOrder) -> Void
    let setGrouping: (StorageGrouping) -> Void
    let setMediaFilter: (StorageMediaFilter) -> Void
    let createFolder: (() -> Void)?
    let editFolder: (() -> Void)?
    let downloadFolder: () -> Void
    let processInput: () -> Void
    let organizeInput: (() -> Void)?
    let reviewLargeFiles: () -> Void
    let refreshSMB: (() -> Void)?
    let reviewDuplicates: () -> Void
    let reviewDeadLinks: () -> Void
    let openSettings: () -> Void
    let openActivity: () -> Void
    let lockStorage: () -> Void
}

private struct StableOptionsMenuButton: UIViewRepresentable {
    let state: VaultOptionsMenuState
    let actions: VaultOptionsMenuActions

    func makeCoordinator() -> Coordinator {
        Coordinator(state: state, actions: actions)
    }

    func makeUIView(context: Context) -> UIButton {
        let button = UIButton(type: .system)
        button.setImage(UIImage(systemName: "ellipsis"), for: .normal)
        button.setPreferredSymbolConfiguration(
            UIImage.SymbolConfiguration(pointSize: 17, weight: .semibold),
            forImageIn: .normal
        )
        button.tintColor = .label
        button.showsMenuAsPrimaryAction = true
        let coordinator = context.coordinator
        button.menu = UIMenu(children: [
            UIDeferredMenuElement.uncached { completion in
                MainActor.assumeIsolated { completion(coordinator.makeMenu().children) }
            }
        ])
        button.accessibilityLabel = "Storage options"
        return button
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UIButton, context: Context) -> CGSize? {
        let size = uiView.intrinsicContentSize
        return CGSize(width: max(size.width, 44), height: max(size.height, 44))
    }

    func updateUIView(_ button: UIButton, context: Context) {
        context.coordinator.actions = actions
        context.coordinator.state = state
    }

    @MainActor
    final class Coordinator {
        var state: VaultOptionsMenuState
        var actions: VaultOptionsMenuActions

        init(state: VaultOptionsMenuState, actions: VaultOptionsMenuActions) {
            self.state = state
            self.actions = actions
        }

        func makeMenu() -> UIMenu {
            if state.hasRefreshSMB {
                let networkSection = UIMenu(
                    title: "Network Folder",
                    options: .displayInline,
                    children: [
                        makeAction(
                            title: "Saved login • Connects in background",
                            imageName: "network",
                            attributes: .disabled
                        ) {},
                        makeAction(title: "Refresh SMB", imageName: "arrow.clockwise") { [weak self] in
                            self?.actions.refreshSMB?()
                        }
                    ]
                )
                return UIMenu(children: [
                    networkSection,
                    UIMenu(
                        title: "",
                        options: .displayInline,
                        children: [makeAction(title: "Lock Storage", imageName: "lock") { [weak self] in
                            self?.actions.lockStorage()
                        }]
                    )
                ])
            }

            // Layout: Select, then a "View" group (layout / filter / sort / group),
            // then folder actions, then a single "Manage" submenu for rarer
            // maintenance tools, and finally app-level items.
            let layoutActions: [UIMenuElement] = [
                makeAction(
                    title: "Grid",
                    imageName: "square.grid.2x2",
                    state: state.viewMode == .grid ? .on : .off
                ) { [weak self] in self?.actions.setViewMode(.grid) },
                makeAction(
                    title: "List",
                    imageName: "list.bullet",
                    state: state.viewMode == .list ? .on : .off
                ) { [weak self] in self?.actions.setViewMode(.list) }
            ]
            var viewChildren: [UIMenuElement] = [
                UIMenu(title: "", options: [.displayInline, .singleSelection], children: layoutActions)
            ]
            if state.viewMode == .grid {
                viewChildren.append(UIMenu(
                    title: "Grid Size",
                    image: UIImage(systemName: "square.grid.3x3"),
                    children: (2...4).map { count in
                        makeAction(
                            title: "\(count) Columns",
                            imageName: "rectangle.split.\(count)",
                            state: state.gridColumnCount == count ? .on : .off
                        ) { [weak self] in self?.actions.setGridColumnCount(count) }
                    }
                ))
            }

            let filterMenu = UIMenu(
                title: "Filter",
                image: UIImage(systemName: state.mediaFilter == .all
                    ? "line.3.horizontal.decrease.circle"
                    : "line.3.horizontal.decrease.circle.fill"),
                children: [
                    makeFilterAction("All Items", filter: .all, imageName: "square.grid.2x2"),
                    makeFilterAction("Images", filter: .images, imageName: "photo"),
                    makeFilterAction("Videos", filter: .videos, imageName: "video"),
                    makeFilterAction("Links", filter: .links, imageName: "link"),
                    makeFilterAction("Documents", filter: .documents, imageName: "doc"),
                    makeFilterAction("Audio", filter: .audio, imageName: "waveform"),
                    makeFilterAction("Notes", filter: .notes, imageName: "note.text"),
                    makeFilterAction("Wallets", filter: .wallets, imageName: "bitcoinsign.circle")
                ]
            )

            let sortMenu = UIMenu(
                title: "Sort By",
                image: UIImage(systemName: "arrow.up.arrow.down"),
                children: [
                    makeSortAction("Newest First", order: .newest, imageName: "arrow.down"),
                    makeSortAction("Oldest First", order: .oldest, imageName: "arrow.up"),
                    makeSortAction("Recently Opened", order: .recentlyOpened, imageName: "clock.arrow.circlepath"),
                    makeSortAction("Name", order: .name, imageName: "textformat"),
                    makeSortAction("Largest First", order: .size, imageName: "arrow.down.right.and.arrow.up.left")
                ]
            )

            let groupingMenu = UIMenu(
                title: "Group By",
                image: UIImage(systemName: "rectangle.3.group"),
                children: [
                    makeGroupingAction("None", value: .none, imageName: "rectangle.3.group"),
                    makeGroupingAction("Date", value: .date, imageName: "calendar"),
                    makeGroupingAction("Type", value: .type, imageName: "doc.on.doc"),
                    makeGroupingAction("Name", value: .name, imageName: "textformat"),
                    makeGroupingAction("Folder", value: .folder, imageName: "folder"),
                    makeGroupingAction("Size", value: .size, imageName: "internaldrive")
                ]
            )
            viewChildren.append(contentsOf: [filterMenu, sortMenu, groupingMenu])

            var folderChildren: [UIMenuElement] = []
            if let createFolder = actions.createFolder {
                folderChildren.append(makeAction(title: "New Folder", imageName: "folder.badge.plus") { createFolder() })
            }
            if let editFolder = actions.editFolder {
                folderChildren.append(makeAction(title: "Edit Folder", imageName: "folder.badge.gearshape") { editFolder() })
            }
            folderChildren.append(makeAction(title: "Download Folder", imageName: "icloud.and.arrow.down") { [weak self] in
                self?.actions.downloadFolder()
            })

            var manageChildren: [UIMenuElement] = [
                makeAction(title: "Process Input Queue", imageName: "tray.and.arrow.down") { [weak self] in
                    self?.actions.processInput()
                }
            ]
            if let organizeInput = actions.organizeInput {
                manageChildren.append(makeAction(title: "Organize Input by Source", imageName: "tray.2") { organizeInput() })
            }
            manageChildren.append(makeAction(title: "Compress Large Media", imageName: "arrow.down.right.and.arrow.up.left") { [weak self] in
                self?.actions.reviewLargeFiles()
            })
            if state.duplicateCount > 0 {
                manageChildren.append(makeAction(
                    title: "Review \(state.duplicateCount) Duplicate\(state.duplicateCount == 1 ? "" : "s")",
                    imageName: "rectangle.on.rectangle"
                ) { [weak self] in self?.actions.reviewDuplicates() })
            }
            if state.deadLinkCount > 0 {
                manageChildren.append(makeAction(
                    title: "Review \(state.deadLinkCount) Dead Link\(state.deadLinkCount == 1 ? "" : "s")",
                    imageName: "link.badge.plus"
                ) { [weak self] in self?.actions.reviewDeadLinks() })
            }
            let manageMenu = UIMenu(
                title: "Manage",
                image: UIImage(systemName: "wrench.and.screwdriver"),
                children: manageChildren
            )

            let appChildren: [UIMenuElement] = [
                makeAction(title: "Activity", imageName: "bell") { [weak self] in
                    self?.actions.openActivity()
                },
                makeAction(title: "Settings", imageName: "gearshape") { [weak self] in
                    self?.actions.openSettings()
                },
                makeAction(title: "Lock Storage", imageName: "lock") { [weak self] in
                    self?.actions.lockStorage()
                }
            ]

            return UIMenu(children: [
                UIMenu(title: "", options: .displayInline, children: [makeAction(
                    title: "Select",
                    imageName: "checkmark.circle",
                    attributes: state.canSelect ? [] : .disabled
                ) { [weak self] in self?.actions.select() }]),
                UIMenu(title: "", options: .displayInline, children: viewChildren),
                UIMenu(title: "", options: .displayInline, children: folderChildren),
                UIMenu(title: "", options: .displayInline, children: [manageMenu]),
                UIMenu(title: "", options: .displayInline, children: appChildren)
            ])
        }

        private func makeFilterAction(_ title: String, filter: StorageMediaFilter, imageName: String) -> UIAction {
            makeAction(
                title: title,
                imageName: imageName,
                state: state.mediaFilter == filter ? .on : .off
            ) { [weak self] in self?.actions.setMediaFilter(filter) }
        }

        private func makeSortAction(_ title: String, order: StorageSortOrder, imageName: String) -> UIAction {
            makeAction(
                title: title,
                imageName: imageName,
                state: state.sortOrder == order ? .on : .off
            ) { [weak self] in self?.actions.setSortOrder(order) }
        }

        private func makeGroupingAction(_ title: String, value: StorageGrouping, imageName: String) -> UIAction {
            makeAction(
                title: title,
                imageName: imageName,
                state: state.grouping == value ? .on : .off
            ) { [weak self] in self?.actions.setGrouping(value) }
        }

        private func makeAction(
            title: String,
            imageName: String,
            state: UIMenuElement.State = .off,
            attributes: UIMenuElement.Attributes = [],
            handler: @escaping () -> Void
        ) -> UIAction {
            UIAction(
                title: title,
                image: UIImage(systemName: imageName),
                attributes: attributes,
                state: state
            ) { _ in handler() }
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

/// Applies the home screen's alert stack, split from the same oversized chain.
private struct HomeAlertsModifier: ViewModifier {
    let host: VaultHomeView

    func body(content: Content) -> some View {
        host.applyHomeAlerts(to: content)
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

private struct BunkrAlbumPill: Identifiable, Equatable {
    let id: UUID
    let name: String
    let url: URL
}

private struct FolderPillBar: View {
    @AppStorage(ContextHighlightColor.defaultsKey) private var highlightColor: ContextHighlightColor = .blue
    let folders: [VaultFolder]
    let hiddenFolders: [VaultFolder]
    let revealHiddenFolders: () -> Void
    let allFolders: [VaultFolder]
    let selectedFolderID: UUID?
    let viewingTwitter: Bool
    let openTwitter: () -> Void
    let smbMounts: [SMBMount]
    let selectedSMBMountID: UUID?
    let viewingFavorites: Bool
    let isViewingFolderFavorites: Bool
    let showsFavoritesPill: Bool
    let exitFolderFavorites: () -> Void
    let mediaFilter: StorageMediaFilter
    let viewingTrash: Bool
    let trashCount: Int
    let folderCounts: [UUID: Int]
    let bunkrAlbums: [BunkrAlbumPill]
    let selectedBunkrAlbumID: UUID?
    let selectBunkrAlbum: (BunkrAlbumPill) -> Void
    let selectHome: () -> Void
    let selectFavorites: () -> Void
    let viewingRecents: Bool
    let showsRecentsPill: Bool
    let selectRecents: () -> Void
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
    let organizeInput: (VaultFolder) -> Void
    let moveFolderToTrash: (VaultFolder) -> Void
    let dropEntries: (Set<UUID>, UUID?) -> Void
    var sourceGroups: [SocialSourceGroup] = []
    var selectedSource: SocialSourceSelection? = nil
    var selectSource: (SocialSourceSelection?) -> Void = { _ in }
    @State private var expandedFolderPath: [UUID] = []
    @State private var pendingInputExpansionID: UUID?
    @State private var showFolderOrderSheet = false
    @State private var iconPickerFolder: VaultFolder?
    @State private var movingFolder: VaultFolder?
    @AppStorage("folderPillDisplayOrder") private var displayOrder = ""

    private var orderItems: [FolderOrderItem] {
        let items = folders.map { FolderOrderItem(id: $0.id.uuidString, name: $0.name, icon: $0.displayIconName) }
        let saved = displayOrder.split(separator: ",").map(String.init)
        let ranks = Dictionary(saved.enumerated().map { ($0.element, $0.offset) }, uniquingKeysWith: { first, _ in first })
        return items.enumerated().sorted { (ranks[$0.element.id] ?? (saved.count + $0.offset)) < (ranks[$1.element.id] ?? (saved.count + $1.offset)) }.map(\.element)
    }

    private var showsNestedRecentsPill: Bool {
        showsRecentsPill
            && selectedFolderID == nil
            && selectedSMBMountID == nil
            && !viewingTrash
            && mediaFilter == .all
    }

    private var showsNestedFavoritesPill: Bool {
        showsFavoritesPill
            && selectedFolderID == nil
            && selectedSMBMountID == nil
            && !viewingTrash
            && mediaFilter == .all
    }

    /// The selected folder's own Favorites sub-pill, shown in the row that
    /// holds that folder's subfolders. Availability already honors the
    /// folder's media filter, so the filter does not hide it.
    private var folderFavoritesParentID: UUID? {
        guard showsFavoritesPill, selectedSMBMountID == nil, !viewingTrash, !viewingFavorites else { return nil }
        return selectedFolderID
    }

    /// The selected folder's own row: its Favorites pill and its source
    /// pills sit beside its subfolders, or alone when it has none showing.
    private var showsStandaloneFolderFavoritesRow: Bool {
        guard let selectedFolderID, folderFavoritesParentID != nil || showsSourcePills else { return false }
        return !expandedRows.contains { $0.parentID == selectedFolderID }
    }

    private var showsSourcePills: Bool {
        selectedFolderID != nil && !viewingTrash && !viewingFavorites && !isViewingFolderFavorites && !sourceGroups.isEmpty
    }

    @ViewBuilder
    private var sourcePlatformPills: some View {
        if showsSourcePills {
            ForEach(sourceGroups) { group in
                let isSelected = selectedSource?.platform == group.platform && selectedSource?.accountKey == nil
                pill("\(group.platform.title) \(group.count)", icon: group.platform.systemImage, selected: isSelected) {
                    selectSource(isSelected ? nil : SocialSourceSelection(platform: group.platform))
                }
                .id("source-\(group.id)")
            }
        }
    }

    private var folderFavoritesPill: some View {
        pill("Favorites", icon: "star.fill", selected: isViewingFolderFavorites) {
            selectFavorites()
        }
        .id("favorites")
    }
    /// Measured pill height plus the row's vertical padding.
    @State private var pillRowHeight: CGFloat = 0

    private var selectedPillID: String {
        if viewingTrash { return "trash" }
        if viewingRecents { return "recents" }
        if viewingFavorites || isViewingFolderFavorites { return "favorites" }
        if let selectedSMBMountID { return "smb-\(selectedSMBMountID.uuidString)" }
        if let selectedFolderID,
           let selected = allFolders.first(where: { $0.id == selectedFolderID }) {
            return pillID(for: selected)
        }
        return "all"
    }

    private var expandedRows: [(parentID: UUID, children: [VaultFolder])] {
        guard let parentID = selectedFolderID, !viewingFavorites else { return [] }
        let children = children(of: parentID)
        return children.isEmpty ? [] : [(parentID, children)]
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

    private func moveDestinations(for source: VaultFolder) -> [MoveFolderDestination] {
        let byID = Dictionary(uniqueKeysWithValues: allFolders.map { ($0.id, $0) })
        var childrenByParent: [UUID: [UUID]] = [:]
        for folder in allFolders {
            if let parentID = folder.parentID { childrenByParent[parentID, default: []].append(folder.id) }
        }
        var subtree: Set<UUID> = [source.id]
        var frontier = [source.id]
        while let parentID = frontier.popLast() {
            for childID in childrenByParent[parentID, default: []] where subtree.insert(childID).inserted {
                frontier.append(childID)
            }
        }
        let grandparentID = source.parentID.flatMap { byID[$0]?.parentID }
        func path(for folder: VaultFolder) -> String {
            var names = [folder.name]
            var cursor = folder.parentID.flatMap { byID[$0] }
            var visited: Set<UUID> = [folder.id]
            while let current = cursor, visited.insert(current.id).inserted {
                names.append(current.name)
                cursor = current.parentID.flatMap { byID[$0] }
            }
            return names.reversed().joined(separator: " › ")
        }
        return allFolders
            .filter { !subtree.contains($0.id) && $0.id != source.parentID }
            .map { folder -> (rank: Int, path: String, folder: VaultFolder) in
                let nearby = folder.parentID == source.parentID || folder.id == grandparentID
                return (nearby ? 1 : 2, path(for: folder), folder)
            }
            .sorted { lhs, rhs in
                if lhs.rank != rhs.rank { return lhs.rank < rhs.rank }
                return lhs.path.localizedStandardCompare(rhs.path) == .orderedAscending
            }
            .map { MoveFolderDestination(folder: $0.folder, path: $0.path, isNearby: $0.rank < 2) }
    }

    var body: some View {
        ScrollViewReader { proxy in
            VStack(alignment: .leading, spacing: 0) {
                if selectedFolderID == nil {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        if showsNestedRecentsPill {
                            pill("Recents", icon: "clock.fill", selected: viewingRecents) {
                                expandedFolderPath.removeAll()
                                selectRecents()
                            }
                            .id("recents")
                            Capsule()
                                .fill(Color(.separator))
                                .frame(width: 1, height: 20)
                                .accessibilityHidden(true)
                        }
                        if showsNestedFavoritesPill {
                            pill("Favorites", icon: "star.fill", selected: selectedPillID == "favorites") {
                                expandedFolderPath.removeAll()
                                selectFavorites()
                            }
                            .id("favorites")
                            Capsule()
                                .fill(Color(.separator))
                                .frame(width: 1, height: 20)
                                .accessibilityHidden(true)
                        }
                        pill("All", icon: "square.grid.2x2.fill", selected: selectedFolderID == nil && selectedSMBMountID == nil && !viewingFavorites && !viewingTrash && !viewingRecents && !viewingTwitter && mediaFilter == .all) {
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
                        }
                        .simultaneousGesture(TapGesture(count: 3).onEnded { revealHiddenFolders() })
                        .accessibilityHint("Triple-tap to reveal hidden folders. Press and hold to reorder folders.")
                        .id("all")
                        pill("Twitter", icon: "folder.fill", selected: viewingTwitter, action: openTwitter)
                            .accessibilityIdentifier("folder.twitter")
                        ForEach(orderItems) { item in
                            if let folder = folders.first(where: { $0.id.uuidString == item.id }) {
                                folderPill(folder)
                                    .id(pillID(for: folder))
                            }
                        }
                        ForEach(bunkrAlbums) { album in
                            pill(album.name, icon: "archivebox.fill", selected: selectedBunkrAlbumID == album.id) {
                                selectBunkrAlbum(album)
                            }
                            .id("bunkr-\(album.id.uuidString)")
                        }
                        ForEach(smbMounts) { mount in
                            smbMountPill(mount)
                                .id("smb-\(mount.id.uuidString)")
                        }
                        pill("Trash", icon: "trash.fill", selected: viewingTrash, action: openTrash)
                            .id("trash")
                    }
                    .padding(.vertical, 6)
                }
                .contentMargins(.horizontal, 16, for: .scrollContent)
                .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
                .scrollClipDisabled()
                .frame(height: pillRowHeight > 0 ? pillRowHeight : nil)
                .accessibilityIdentifier("FolderPillBar")

                if !hiddenFolders.isEmpty && selectedSMBMountID == nil && !viewingFavorites && !viewingTrash && mediaFilter == .all {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(hiddenFolders) { folder in
                                folderPill(folder)
                                    .id(pillID(for: folder))
                            }
                        }
                        .padding(.vertical, 6)
                    }
                    .contentMargins(.horizontal, 16, for: .scrollContent)
                    .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
                    .scrollClipDisabled()
                    .frame(height: pillRowHeight > 0 ? pillRowHeight : nil)
                    .accessibilityIdentifier("AllSubfolderPillBar")
                    .transition(.move(edge: .top).combined(with: .opacity))
                }
                }

                ForEach(Array(expandedRows.enumerated()), id: \.offset) { depth, row in
                    ScrollView(.horizontal, showsIndicators: false) {
                        LazyHStack(spacing: 8) {
                            if row.parentID == folderFavoritesParentID {
                                folderFavoritesPill
                            }
                            ForEach(row.children) { folder in
                            folderPill(folder)
                                    .id(pillID(for: folder))
                            }
                            if row.parentID == selectedFolderID {
                                sourcePlatformPills
                            }
                        }
                        .padding(.vertical, 6)
                    }
                    .contentMargins(.horizontal, 16, for: .scrollContent)
                    .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
                    .scrollClipDisabled()
                    .frame(height: pillRowHeight > 0 ? pillRowHeight : nil)
                    .accessibilityIdentifier(depth == 0 ? "FolderSubfolderPillBar" : "FolderSubfolderPillBar-\(depth + 1)")
                    .transition(.move(edge: .top).combined(with: .opacity))
                }

                if showsStandaloneFolderFavoritesRow {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            if folderFavoritesParentID != nil { folderFavoritesPill }
                            sourcePlatformPills
                        }
                        .padding(.vertical, 6)
                    }
                    .contentMargins(.horizontal, 16, for: .scrollContent)
                    .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
                    .scrollClipDisabled()
                    .frame(height: pillRowHeight > 0 ? pillRowHeight : nil)
                    .accessibilityIdentifier("FolderFavoritesPillBar")
                    .transition(.move(edge: .top).combined(with: .opacity))
                }

                if showsSourcePills {
                    if let selectedSource,
                       let group = sourceGroups.first(where: { $0.platform == selectedSource.platform }),
                       !group.accounts.isEmpty {
                        sourcePillRow(identifier: "SocialAccountPillBar") {
                            ForEach(group.accounts) { account in
                                let isSelected = selectedSource.accountKey == account.key
                                pill("\(account.title) \(account.count)", icon: "person.crop.circle", selected: isSelected) {
                                    selectSource(SocialSourceSelection(platform: group.platform, accountKey: isSelected ? nil : account.key))
                                }
                                .id("account-\(account.id)")
                            }
                        }
                    }
                }
            }
            .onPreferenceChange(FolderPillHeightKey.self) { height in
                guard height > 0 else { return }
                let padded = height + 12 // 6pt top and bottom row padding
                guard abs(pillRowHeight - padded) > 0.5 else { return }
                pillRowHeight = padded
            }
            .onAppear { scrollSelectedPillToLeading(proxy) }
            .sheet(isPresented: $showFolderOrderSheet) {
                FolderOrderSheet(
                    folders: orderItems,
                    showingHiddenFolders: showingHiddenFolders,
                    commit: { ids in
                        let visible = Set(orderItems.map(\.id))
                        var iterator = ids.makeIterator()
                        let previous = displayOrder.split(separator: ",").map(String.init)
                        let merged = previous.map { visible.contains($0) ? (iterator.next() ?? $0) : $0 }
                        displayOrder = (merged + Array(iterator)).joined(separator: ",")
                        reorderFolders(ids.compactMap(UUID.init(uuidString:)))
                    }
                )
            }
            .sheet(item: $movingFolder) { folder in
                MoveItemsSheet(
                    itemCount: 1,
                    sourceFolderID: folder.parentID,
                    destinations: moveDestinations(for: folder),
                    title: "Move \(folder.name)",
                    move: { destinationID in
                        movingFolder = nil
                        moveFolder(folder, destinationID)
                    },
                    cancel: { movingFolder = nil }
                )
            }
            .sheet(item: $iconPickerFolder) { folder in
                NavigationStack {
                    FolderSymbolPicker(iconName: Binding(
                        get: { allFolders.first(where: { $0.id == folder.id })?.displayIconName ?? folder.displayIconName },
                        set: { changeIcon(folder, $0) }
                    ))
                    .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Done") { iconPickerFolder = nil } } }
                }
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
                // Reveal subfolder pills as soon as a folder becomes selected,
                // not only on a second tap, so their existence is discoverable.
                if let selectedFolderID, !viewingFavorites,
                   !children(of: selectedFolderID).isEmpty,
                   !expandedFolderPath.contains(selectedFolderID) {
                    withAnimation(.snappy) { expandedFolderPath.append(selectedFolderID) }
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
        guard selectedFolderID == nil else { return }
        let id = selectedPillID
        Task { @MainActor in
            await Task.yield()
            withAnimation(.snappy) { proxy.scrollTo(id, anchor: .leading) }
        }
    }

    private func handleFolderTap(_ folder: VaultFolder) {
        if selectedFolderID == folder.id && isViewingFolderFavorites {
            withAnimation(.snappy) { exitFolderFavorites() }
            return
        }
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
            ? (isInput ? "Tap again to organize by source and show subfolders" : "Tap again to hide subfolders")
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
        Button("Change Icon", systemImage: "square.grid.2x2") { iconPickerFolder = folder }
        Button("Reorder Folders", systemImage: "arrow.up.arrow.down") { showFolderOrderSheet = true }
        // Destinations are ranked only once this sheet opens. Building the
        // submenu inline ran for every pill on every render, which froze
        // folders holding hundreds of generated account subfolders.
        Button("Move Folder…", systemImage: "folder") { movingFolder = folder }
        Divider()
        Button(role: .destructive) { moveFolderToTrash(folder) } label: {
            Label("Move to Trash", systemImage: "trash")
        }
    }

    @ViewBuilder
    private func sourcePillRow<Content: View>(identifier: String, @ViewBuilder content: () -> Content) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            LazyHStack(spacing: 8) { content() }
                .padding(.vertical, 6)
        }
        .contentMargins(.horizontal, 16, for: .scrollContent)
        .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
        .scrollClipDisabled()
        .frame(height: pillRowHeight > 0 ? pillRowHeight : nil)
        .accessibilityIdentifier(identifier)
        .transition(.move(edge: .top).combined(with: .opacity))
    }

    private func pill(_ title: String, icon: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) { pillLabel(title, icon: icon, selected: selected) }
            .buttonStyle(.plain)
            .glassEffect(selected ? .regular.tint(highlightColor.color).interactive() : .regular.interactive(), in: .capsule)
            .measurePillHeight()
    }

    private func pillLabel(_ title: String, icon: String, selected: Bool) -> some View {
        Label(title, systemImage: icon)
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(selected ? Color.white : Color.primary)
            .lineLimit(1)
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
    }

    private func iconLabel(_ icon: String) -> String {
        icon
            .replacingOccurrences(of: ".fill", with: "")
            .replacingOccurrences(of: ".", with: " ")
            .capitalized
    }
}

private extension View {
    /// Reports this pill's rendered height so the surrounding row can be
    /// clamped to its content instead of expanding into the navigation bar.
    func measurePillHeight() -> some View {
        background {
            GeometryReader { proxy in
                Color.clear
                    .preference(key: FolderPillHeightKey.self, value: proxy.size.height)
                    .allowsHitTesting(false)
            }
        }
    }
}

private struct ImagePreviewRequest: Identifiable {
    let id = UUID()
    let initialID: UUID
    let entries: [VaultEntry]
}

struct VaultOpeningSelection {
    private var pendingID: UUID?

    mutating func begin() -> UUID {
        let id = UUID()
        pendingID = id
        return id
    }

    mutating func claim(_ id: UUID) -> Bool {
        guard pendingID == id else { return false }
        pendingID = nil
        return true
    }

    mutating func invalidate() {
        pendingID = nil
    }
}

private struct MediaPlaybackRequest: Identifiable {
    let id = UUID()
    let entry: VaultEntry
}

private struct MediaPlaybackLoadingView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var model: VaultViewModel
    let request: MediaPlaybackRequest
    @State private var playback: (asset: AVURLAsset, retained: AnyObject?)?
    @State private var didFail = false

    var body: some View {
        Group {
            if let playback {
                if request.entry.kind == .video {
                    FullScreenVideoViewer(model: model, request: VideoPreviewRequest(
                        entry: request.entry, asset: playback.asset, retained: playback.retained
                    ))
                } else {
                    AudioPlayerView(model: model, request: AudioPlayerRequest(
                        entry: request.entry, asset: playback.asset, retained: playback.retained
                    ))
                }
            } else {
                ZStack(alignment: .topLeading) {
                    Color.black.ignoresSafeArea()
                    Group {
                        if didFail {
                            ContentUnavailableView(
                                "Couldn’t Open Media", systemImage: "exclamationmark.triangle",
                                description: Text("Close and tap the item to try again.")
                            )
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    if !didFail {
                        CloudDownloadPill(model: model, entry: request.entry)
                            .padding(.top, 8)
                    }
                    Button { dismiss() } label: {
                        Image(systemName: "chevron.down")
                            .font(.headline)
                            .foregroundStyle(.white)
                            .frame(width: 44, height: 44)
                            .glassEffect(.regular.interactive(), in: .circle)
                    }
                    .buttonStyle(.plain)
                    .padding()
                    .accessibilityLabel("Close Viewer")
                    .accessibilityIdentifier("ClosePlayback")
                }
                .preferredColorScheme(.dark)
            }
        }
        .task(id: request.id) {
            let preparation = Task {
                let result = await model.videoPlaybackAsset(for: request.entry)
                guard model.isUnlocked else { return }
                playback = result
                didFail = result == nil
            }
            await preparation.value
        }
    }
}

private struct VideoPreviewRequest: Identifiable {
    let id = UUID()
    let entry: VaultEntry
    let asset: AVURLAsset
    // Keeps the streaming resource loader delegate alive for as long as this
    // request (and the player built from it) is in use; AVFoundation only
    // holds a weak reference. `nil` when playing from a fully-decrypted file.
    let retained: AnyObject?
}

private struct FullScreenVideoViewer: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @ObservedObject var model: VaultViewModel
    let request: VideoPreviewRequest
    @State private var player: AVPlayer
    @State private var isScrubbing = false

    private var isHidden: Bool { model.entryIsInHiddenFolder(request.entry) }
    private var isFavorite: Bool { (model.entry(withID: request.entry.id) ?? request.entry).favorite }

    init(model: VaultViewModel, request: VideoPreviewRequest) {
        self.model = model
        self.request = request
        let player = AVPlayer(playerItem: AVPlayerItem(asset: request.asset))
        player.allowsExternalPlayback = true
        player.audiovisualBackgroundPlaybackPolicy = model.entryIsInHiddenFolder(request.entry) ? .pauses : .continuesIfPossible
        _player = State(initialValue: player)
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            VideoLayerView(player: player)
                .ignoresSafeArea()
                .contentShape(Rectangle())
                .onTapGesture {
                    if player.rate == 0 { player.playImmediately(atRate: 1) } else { player.pause() }
                }
                .contextMenu {
                    VideoCompressionMenu(entry: request.entry) { choice in
                        player.pause()
                        dismiss()
                        Task { await model.recompressVideos(ids: [request.entry.id], choice: choice) }
                    }
                }
        }
        .overlay(alignment: .top) {
            HStack {
                viewerButton("xmark", label: "Close Viewer") { dismiss() }
                Spacer()
                viewerButton(isFavorite ? "star.fill" : "star", label: isFavorite ? "Remove from Favorites" : "Add to Favorites") {
                    let entry = model.entry(withID: request.entry.id) ?? request.entry
                    model.setFavorite(!entry.favorite, for: entry)
                }
                .sensoryFeedback(.selection, trigger: isFavorite)
            }
            .padding(.horizontal, 14)
            .padding(.top, 10)
        }
        .overlay(alignment: .bottom) {
            VideoPlaybackControls(player: player, isScrubbing: $isScrubbing)
                .padding(.horizontal, 14)
                .padding(.bottom, 24)
        }
        .statusBarHidden(true)
        .onAppear {
            MediaPlaybackAudioSession.prepare(player)
            player.playImmediately(atRate: 1)
        }
        .onChange(of: scenePhase) { _, phase in
            if (phase == .inactive || phase == .background) && isHidden { player.pause() }
        }
        .onDisappear { player.pause() }
        .modifier(ViewerSwipeToDismiss(isEnabled: !isScrubbing))
    }

    private func viewerButton(_ symbol: String, label: String, action: @escaping () -> Void) -> some View {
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

struct ViewerSwipeToDismiss: ViewModifier {
    @Environment(\.dismiss) private var dismiss
    @State private var verticalOffset: CGFloat = 0
    @State private var isDismissing = false
    @State private var dragStart: CGPoint?
    @State private var tracksDrag = false
    var isEnabled = true
    var onSwipeUp: (() -> Void)? = nil
    @State private var tracksUpwardDrag = false

    func body(content: Content) -> some View {
        content
            .offset(y: verticalOffset)
            .simultaneousGesture(
                DragGesture(minimumDistance: 16, coordinateSpace: .local)
                    .onChanged { value in
                        // Decide once per drag so a sideways scrub that drifts down never becomes a dismiss.
                        if dragStart != value.startLocation {
                            dragStart = value.startLocation
                            tracksUpwardDrag = isEnabled && !isDismissing && onSwipeUp != nil
                                && value.translation.height < 0 && abs(value.translation.height) > abs(value.translation.width)
                            tracksDrag = isEnabled
                                && !isDismissing
                                && value.translation.height > 0
                                && abs(value.translation.height) > abs(value.translation.width)
                        }
                        guard tracksDrag, isEnabled, !isDismissing else {
                            if verticalOffset != 0, !isDismissing { withAnimation(.snappy) { verticalOffset = 0 } }
                            return
                        }
                        verticalOffset = max(value.translation.height, 0)
                    }
                    .onEnded { value in
                        let tracked = tracksDrag && dragStart == value.startLocation
                        let upward = tracksUpwardDrag && dragStart == value.startLocation
                        tracksUpwardDrag = false
                        dragStart = nil
                        tracksDrag = false
                        guard !isDismissing else { return }
                        if upward && isEnabled && (value.translation.height < -120 || value.predictedEndTranslation.height < -220) {
                            onSwipeUp?()
                            return
                        }
                        let shouldDismiss = tracked && isEnabled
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

private struct ImageViewer: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var model: VaultViewModel
    let request: ImagePreviewRequest
    @State private var selectedID: UUID
    @State private var entries: [VaultEntry]
    @State private var showDetails = false
    @State private var shareItem: ViewerShareItem?
    @State private var videoPlayback: MediaPlaybackRequest?
    @State private var isScrubbing = false
    @Binding var viewedID: UUID?

    init(model: VaultViewModel, request: ImagePreviewRequest, viewedID: Binding<UUID?>) {
        self.model = model
        self.request = request
        _viewedID = viewedID
        _selectedID = State(initialValue: request.initialID)
        _entries = State(initialValue: request.entries)
    }

    private var selectedEntry: VaultEntry? {
        entries.first { $0.id == selectedID }
    }

    var body: some View {
        let selectedIndex = currentIndex
        NavigationStack {
            TabView(selection: $selectedID) {
                ForEach(Array(entries.enumerated()), id: \.element.id) { index, entry in
                    PagedMedia(model: model, entry: entry, distance: abs(index - selectedIndex), isScrubbing: $isScrubbing) {
                        videoPlayback = MediaPlaybackRequest(entry: entry)
                    }
                        .tag(entry.id)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
            .scrollDisabled(isScrubbing)
            .background(Color.black.ignoresSafeArea())
            .navigationTitle(selectedEntry?.originalName ?? "Media")
            .navigationBarTitleDisplayMode(.inline)
            .navigationSubtitle(isVideoSelected ? "\(selectedIndex + 1) of \(entries.count)" : "")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button { dismiss() } label: { Image(systemName: "chevron.down") }
                        .accessibilityLabel("Close Viewer")
                }
                if isVideoSelected {
                    videoToolbarActions
                } else {
                    photoToolbarActions
                }
            }
            .toolbarColorScheme(.dark, for: .navigationBar)
            .toolbarColorScheme(.dark, for: .bottomBar)
        }
        .preferredColorScheme(.dark)
        .onChange(of: selectedID, initial: true) { _, id in viewedID = id }
        .modifier(ViewerSwipeToDismiss(isEnabled: !isScrubbing))
        .sheet(isPresented: $showDetails) {
            if let entry = selectedEntry { MediaDetailsView(model: model, entry: entry) }
        }
        .sheet(item: $shareItem) { ActivityShareSheet(url: $0.url) }
        .fullScreenCover(item: $videoPlayback) { MediaPlaybackLoadingView(model: model, request: $0) }
    }

    private var currentIndex: Int {
        entries.firstIndex(where: { $0.id == selectedID }) ?? 0
    }

    private var isVideoSelected: Bool {
        selectedEntry?.kind == .video
    }

    @ToolbarContentBuilder
    private var photoToolbarActions: some ToolbarContent {
        ToolbarItem(placement: .bottomBar) { trashButton }
        ToolbarSpacer(.flexible, placement: .bottomBar)
        ToolbarItem(placement: .bottomBar) {
            ViewerPageIndicator(index: currentIndex, count: entries.count)
        }
        ToolbarSpacer(.flexible, placement: .bottomBar)
        ToolbarItem(placement: .bottomBar) { favoriteButton }
        ToolbarItem(placement: .bottomBar) { optionsMenu }
    }

    @ToolbarContentBuilder
    private var videoToolbarActions: some ToolbarContent {
        ToolbarItem(placement: .topBarTrailing) { optionsMenu }
        ToolbarItem(placement: .topBarTrailing) { favoriteButton }
        ToolbarItem(placement: .topBarTrailing) { trashButton }
    }

    private var trashButton: some View {
        Button(role: .destructive) { moveCurrentToTrash() } label: {
            Image(systemName: "trash")
        }
        .accessibilityLabel("Move to Trash")
    }

    private var favoriteButton: some View {
        Button { toggleCurrentFavorite() } label: {
            Image(systemName: selectedEntry?.favorite == true ? "star.fill" : "star")
        }
        .accessibilityLabel(selectedEntry?.favorite == true ? "Remove from Favorites" : "Add to Favorites")
        .sensoryFeedback(.selection, trigger: selectedEntry?.favorite == true)
    }

    private var optionsMenu: some View {
        Menu {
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

    private func moveCurrentToTrash() {
        guard let entry = selectedEntry, let index = entries.firstIndex(of: entry) else { return }
        model.moveToTrash(entryIDs: [entry.id])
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

    private var entries: [VaultEntry] { model.compressibleMediaEntries.sorted { $0.lastAccessDate > $1.lastAccessDate } }

    private var videos: [VaultEntry] {
        model.compressibleVideoEntries.sorted { $0.lastAccessDate > $1.lastAccessDate }
    }

    private var photos: [VaultEntry] {
        model.compressiblePhotoEntries.sorted { $0.lastAccessDate > $1.lastAccessDate }
    }

    var body: some View {
        NavigationStack {
            List(selection: $selected) {
                if entries.isEmpty {
                    ContentUnavailableView("No Large Media to Compress", systemImage: "checkmark.circle", description: Text("There are no videos or photos available in this view for a compression pass."))
                } else {
                    Section {
                        Picker("Compression", selection: $quality) {
                            Text("High Quality").tag(MediaCompressionChoice.fullHD)
                            Text("Smaller").tag(MediaCompressionChoice.HD)
                        }
                        .pickerStyle(.segmented)
                        Button(selected.count == entries.count ? "Deselect All" : "Select All") {
                            selected = selected.count == entries.count ? [] : Set(entries.map(\.id))
                        }
                    } footer: {
                        Text("Cloud-only items download when compression starts. Large photos are downsampled and re-encoded; transparent images keep their alpha. Progress appears in Notifications. Originals are removed only after their replacements are safely encrypted and saved.")
                    }
                    Section("Videos") {
                        ForEach(videos) { entry in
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
                    if !photos.isEmpty {
                        Section("Large Photos") {
                            ForEach(photos) { entry in
                                HStack {
                                    Image(systemName: "photo.fill").foregroundStyle(.secondary)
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
            }
            .environment(\.editMode, .constant(.active))
            .navigationTitle("Compress Large Media")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Compress") {
                        let ids = selected
                        dismiss()
                        Task { await model.recompressMedia(ids: ids, choice: quality) }
                    }
                    .disabled(selected.isEmpty)
                }
            }
        }
        .presentationDetents([.medium, .large])
        .onAppear {
            if selected.isEmpty { selected = Set(entries.map(\.id)) }
        }
    }
}

private struct MangaLibraryReadingManager: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var model: VaultViewModel
    let folders: [VaultFolder]
    @State private var selection = Set<UUID>()
    @State private var showGapReport = false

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
            .sheet(isPresented: $showGapReport) {
                MangaGapReportView(model: model, folders: folders)
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } }
                ToolbarItem(placement: .primaryAction) {
                    Menu {
                        Button("Check Missing Chapters", systemImage: "number.square") { showGapReport = true }
                        Divider()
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
    let distance: Int
    @Binding var isScrubbing: Bool
    let play: () -> Void
    @State private var loadFailed = false
    @State private var retryGeneration = 0
    @State private var image: UIImage?
    @State private var poster: UIImage?
    @State private var animatedURL: URL?

    private static let preloadRadius = 2
    private static let retainRadius = 3

    private var isSelected: Bool { distance == 0 }
    private var shouldLoad: Bool { distance <= Self.preloadRadius }

    var body: some View {
        GeometryReader { proxy in
            Group {
                if entry.kind == .video {
                    LibraryVideoPage(model: model, entry: entry, poster: poster,
                                     isSelected: isSelected, isNearby: distance <= 1, isScrubbing: $isScrubbing)
                } else if let image {
                    ZoomableImage(image: image, animatedURL: animatedURL, isPlaying: isSelected && scenePhase == .active)
                } else if loadFailed {
                    Button("Retry Image") {
                        loadFailed = false
                        retryGeneration += 1
                    }
                    .tint(.white)
                } else if let poster {
                    Image(uiImage: poster)
                        .resizable()
                        .scaledToFit()
                } else {
                    ProgressView().tint(.white)
                }
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
        }
        .task(id: "\(entry.id)-\(shouldLoad)-\(retryGeneration)") {
            guard shouldLoad else { return }
            let priority: TaskPriority = isSelected ? .userInitiated : .utility
            if poster == nil, image == nil, let thumbnailURL = await model.thumbnailURL(for: entry) {
                let thumbnail = await VaultImageLoader.thumbnailImage(at: thumbnailURL, priority: priority)
                guard !Task.isCancelled else { return }
                poster = thumbnail
            }
            guard entry.kind != .video, image == nil else { return }
            guard let url = await model.previewURL(for: entry) else {
                if !Task.isCancelled { loadFailed = true }
                return
            }
            guard !Task.isCancelled else { return }
            let isAnimated = await Task.detached(priority: priority) {
                VaultImageLoader.isAnimatedImage(at: url)
            }.value
            let loaded = await VaultImageLoader.mangaPageImage(at: url, maxPixelSize: 4096, priority: priority)
            guard !Task.isCancelled else { return }
            animatedURL = isAnimated ? url : nil
            image = loaded
            loadFailed = loaded == nil
        }
        .onChange(of: distance) { _, newDistance in
            guard newDistance > Self.retainRadius else { return }
            image = nil
            animatedURL = nil
        }
    }
}

/// Plays a library video in place, the way archived posts do: it starts muted
/// as soon as its page is selected and pauses when swiped away.
private struct LibraryVideoPage: View {
    @Environment(\.scenePhase) private var scenePhase
    @ObservedObject var model: VaultViewModel
    let entry: VaultEntry
    let poster: UIImage?
    let isSelected: Bool
    let isNearby: Bool
    @Binding var isScrubbing: Bool
    @State private var player: AVPlayer?
    @State private var retained: AnyObject?
    @State private var isReadyForDisplay = false
    @State private var didFail = false
    @State private var usedPreviewFallback = false

    private var shouldPlay: Bool { isSelected && scenePhase == .active }

    var body: some View {
        Group {
            if let player {
                ContextVideoPlayerView(
                    player: player,
                    poster: isReadyForDisplay ? nil : poster,
                    play: { player.playImmediately(atRate: 1) },
                    isScrubbing: $isScrubbing
                )
                .task(id: ObjectIdentifier(player)) {
                    for await status in player.publisher(for: \.timeControlStatus).values where status == .playing {
                        isReadyForDisplay = true
                        break
                    }
                }
                .task(id: ObjectIdentifier(player)) {
                    guard let item = player.currentItem else { return }
                    for await status in item.publisher(for: \.status).values where status == .failed {
                        await fallBackToDecryptedPreview()
                        return
                    }
                }
            } else if didFail {
                ContentUnavailableView("Couldn’t Play Video", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.white)
            } else {
                ZStack(alignment: .top) {
                    if let poster {
                        Image(uiImage: poster).resizable().scaledToFit()
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                    CloudDownloadPill(model: model, entry: entry)
                        .padding(.top, 64)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task(id: isNearby) {
            guard isNearby else { release(); return }
            guard player == nil else { return }
            guard let result = await model.videoPlaybackAsset(for: entry), !Task.isCancelled else {
                if !Task.isCancelled { didFail = true }
                return
            }
            let player = AVPlayer(playerItem: AVPlayerItem(asset: result.asset))
            player.allowsExternalPlayback = true
            player.audiovisualBackgroundPlaybackPolicy = model.entryIsInHiddenFolder(entry) ? .pauses : .continuesIfPossible
            player.isMuted = true
            retained = result.retained
            self.player = player
            apply(shouldPlay)
        }
        .onChange(of: shouldPlay) { _, play in apply(play) }
        .onDisappear { player?.pause() }
    }

    private func apply(_ play: Bool) {
        guard let player else { return }
        if play {
            let muted = player.isMuted
            MediaPlaybackAudioSession.prepare(player)
            player.isMuted = muted
            player.playImmediately(atRate: 1)
        } else {
            player.pause()
        }
    }

    private func fallBackToDecryptedPreview() async {
        guard !usedPreviewFallback else {
            didFail = true
            return
        }
        usedPreviewFallback = true
        guard let url = await model.previewURL(for: entry), !Task.isCancelled else {
            if !Task.isCancelled { didFail = true }
            return
        }
        let fallback = AVPlayer(url: url)
        fallback.allowsExternalPlayback = true
        fallback.audiovisualBackgroundPlaybackPolicy = model.entryIsInHiddenFolder(entry) ? .pauses : .continuesIfPossible
        fallback.isMuted = true
        retained = nil
        isReadyForDisplay = false
        player = fallback
        apply(shouldPlay)
    }

    private func release() {
        player?.pause()
        player = nil
        retained = nil
        isReadyForDisplay = false
    }
}

struct VideoPosterPlayButton: View {
    let poster: UIImage?
    let action: () -> Void

    var body: some View {
        ZStack {
            if let poster {
                Image(uiImage: poster)
                    .resizable()
                    .scaledToFit()
            }
            Button(action: action) {
                Image(systemName: "play.fill")
                    .font(.system(size: 28, weight: .semibold))
                    .foregroundStyle(.white)
                    .offset(x: 2)
                    .frame(width: 76, height: 76)
                    .contentShape(Circle())
                    .glassEffect(.regular.interactive(), in: .circle)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Play Video")
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

@MainActor
enum NativeVideoPresenter {
    static func present(_ player: AVPlayer, retaining resource: AnyObject? = nil) {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        guard let root = (scenes.first { $0.activationState == .foregroundActive } ?? scenes.first)?
            .keyWindow?.rootViewController else { return }
        var presenter = root
        while let next = presenter.presentedViewController, !next.isBeingDismissed { presenter = next }
        let controller = PausingPlayerViewController()
        controller.player = player
        controller.retainedResource = resource
        controller.allowsPictureInPicturePlayback = true
        controller.updatesNowPlayingInfoCenter = true
        // Over-full-screen keeps the pager underneath alive, so its onDisappear
        // doesn't pause or release the player that is now on screen.
        controller.modalPresentationStyle = .overFullScreen
        player.allowsExternalPlayback = true
        MediaPlaybackAudioSession.prepare(player)
        presenter.present(controller, animated: true) { player.play() }
    }
}

final class PausingPlayerViewController: AVPlayerViewController, AVPlayerViewControllerDelegate {
    var retainedResource: AnyObject?
    private var isInPictureInPicture = false

    override func viewDidLoad() {
        super.viewDidLoad()
        delegate = self
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if isBeingDismissed, !isInPictureInPicture { player?.pause() }
    }

    nonisolated func playerViewControllerWillStartPictureInPicture(_ controller: AVPlayerViewController) {
        MainActor.assumeIsolated { isInPictureInPicture = true }
    }

    nonisolated func playerViewControllerDidStopPictureInPicture(_ controller: AVPlayerViewController) {
        MainActor.assumeIsolated { isInPictureInPicture = false }
    }
}

struct ZoomableImage: UIViewRepresentable {
    let image: UIImage
    var animatedURL: URL? = nil
    var isPlaying = true
    var onZoomChanged: ((Bool) -> Void)? = nil

    func makeCoordinator() -> Coordinator {
        let coordinator = Coordinator()
        coordinator.onZoomChanged = onZoomChanged
        return coordinator
    }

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
        context.coordinator.onZoomChanged = onZoomChanged
        if context.coordinator.poster !== image {
            context.coordinator.playback.stop()
            context.coordinator.poster = image
            context.coordinator.imageView.image = image
            scrollView.setZoomScale(1, animated: false)
        }
        context.coordinator.playback.update(url: animatedURL, isPlaying: isPlaying, imageView: context.coordinator.imageView)
    }

    static func dismantleUIView(_ scrollView: UIScrollView, coordinator: Coordinator) {
        coordinator.playback.stop()
        coordinator.imageView.image = nil
        coordinator.poster = nil
    }

    final class Coordinator: NSObject, UIScrollViewDelegate {
        let imageView = UIImageView()
        let playback = VaultGIFPlayback()
        var poster: UIImage?
        weak var scrollView: UIScrollView?
        var onZoomChanged: ((Bool) -> Void)?

        func viewForZooming(in scrollView: UIScrollView) -> UIView? { imageView }

        func scrollViewDidZoom(_ scrollView: UIScrollView) {
            onZoomChanged?(scrollView.zoomScale > scrollView.minimumZoomScale + 0.01)
        }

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
    var isSelected: Bool = false
    var isSelecting: Bool = false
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
                    HStack(spacing: 5) {
                        Text(folder.name).font(.headline).foregroundStyle(.primary)
                        if folder.favorite {
                            Image(systemName: "star.fill")
                                .font(.caption)
                                .foregroundStyle(Color.yellow)
                                .accessibilityHidden(true)
                        }
                    }
                    Text("\(chapters.count) chapter\(chapters.count == 1 ? "" : "s") • \(totalSize) • \(percent)% read")
                        .font(.subheadline).foregroundStyle(.secondary)
                        .lineLimit(1)
                    ProgressView(value: Double(percent), total: 100)
                }
                Spacer()
                ZStack {
                    if isSelecting {
                        Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                            .font(.title3)
                            .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
                    } else {
                        Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
                    }
                }
                .frame(width: 44, height: 44)
            }
            .padding(.vertical, 7)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .task(id: "\(folder.id.uuidString)-\(chapters.map { $0.thumbnailBlobName ?? "missing" }.joined(separator: "|"))", priority: .userInitiated) {
            if let custom = await model.folderCoverURL(for: folder) {
                cover = await VaultImageLoader.thumbnailImage(at: custom)
                return
            }
            guard let first = chapters.sorted(by: {
                ($0.bookChapter ?? $0.bookVolume ?? .greatestFiniteMagnitude) < ($1.bookChapter ?? $1.bookVolume ?? .greatestFiniteMagnitude)
            }).first,
            let url = await model.thumbnailURL(for: first) else { return }
            cover = await VaultImageLoader.thumbnailImage(at: url)
        }
    }
}

private enum StorageGridMetrics {
    static let spacing: CGFloat = 12
    static let horizontalInset: CGFloat = 12
    static let cardHeight: CGFloat = 188
    static let metadataHeight: CGFloat = 54
    static let compactCardHeight: CGFloat = 128
    static let compactMetadataHeight: CGFloat = 18
    static let compactCardMinimumWidth: CGFloat = 84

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
    let folders: [FolderOrderItem]
    let showingHiddenFolders: Bool
    let commit: ([String]) -> Void
    @State private var ordered: [FolderOrderItem] = []

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(ordered) { folder in
                        Label(folder.name, systemImage: folder.icon)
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
    var compact: Bool = false
    var isSelected: Bool = false
    var isSelecting: Bool = false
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

    private var readingPosition: String {
        guard let chapter = chapters.filter({ $0.lastPageIndex != nil }).max(by: {
            ($0.lastReadAt ?? .distantPast) < ($1.lastReadAt ?? .distantPast)
        }) else { return "Not started" }
        let page = (chapter.lastPageIndex ?? 0) + 1
        let pageLabel = chapter.pageCount.map { "Page \(page) of \($0)" } ?? "Page \(page)"
        if let number = chapter.bookChapter {
            return "Ch \(number.formatted()) • \(pageLabel)"
        }
        return pageLabel
    }

    var body: some View {
        Button(action: open) {
            VStack(alignment: .leading, spacing: compact ? 5 : 8) {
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
                    if isSelecting {
                        Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                            .font(.title2).symbolRenderingMode(.palette)
                            .foregroundStyle(.white, isSelected ? Color.accentColor : Color.black.opacity(0.35))
                            .frame(width: 44, height: 44)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                    } else {
                        Text("\(percent)%")
                            .font(.caption2.bold()).monospacedDigit().foregroundStyle(.white)
                            .padding(.horizontal, 7).padding(.vertical, 4)
                            .glassEffect(.regular, in: .capsule)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing).padding(7)
                    }
                }
                .aspectRatio(1, contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: compact ? 14 : 13))
                if compact {
                    Text(folder.name)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, minHeight: StorageGridMetrics.compactMetadataHeight, maxHeight: StorageGridMetrics.compactMetadataHeight, alignment: .topLeading)
                        .clipped()
                } else {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 5) {
                            Text(folder.name).font(.caption.weight(.semibold)).lineLimit(1).foregroundStyle(.primary)
                            if folder.favorite {
                                Image(systemName: "star.fill")
                                    .font(.caption2)
                                    .foregroundStyle(Color.yellow)
                                    .accessibilityHidden(true)
                            }
                        }
                        Text("\(chapters.count) chapters")
                            .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                        Text(readingPosition)
                            .font(.caption2).foregroundStyle(.secondary).lineLimit(2)
                    }
                                                .frame(maxWidth: .infinity, minHeight: StorageGridMetrics.metadataHeight, maxHeight: StorageGridMetrics.metadataHeight, alignment: .topLeading)
                        .clipped()
                }
            }
            .frame(maxWidth: .infinity, alignment: .topLeading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .task(id: "\(folder.id.uuidString)-\(chapters.map { $0.thumbnailBlobName ?? "missing" }.joined(separator: "|"))", priority: .userInitiated) {
            if let custom = await model.folderCoverURL(for: folder) { cover = await VaultImageLoader.thumbnailImage(at: custom); return }
            guard let first = chapters.sorted(by: { ($0.bookChapter ?? .greatestFiniteMagnitude) < ($1.bookChapter ?? .greatestFiniteMagnitude) }).first,
                  let url = await model.thumbnailURL(for: first) else { return }
            cover = await VaultImageLoader.thumbnailImage(at: url)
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

private extension VaultEntry {
    var homeNotePreview: String? {
        guard isSecureNote || isMarkdownFile else { return nil }
        return VaultNoteService.cardPreview(from: ocrText ?? "")
            ?? VaultNoteService.cardPreview(from: linkSubtitle ?? "")
    }
}

private struct VaultNoteCardPreview: View {
    let text: String?
    let compact: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Image(systemName: "note.text")
                .font(.caption.weight(.medium))
                .foregroundStyle(.tertiary)
                .accessibilityHidden(true)
            Text(text ?? "No text preview")
                .font(compact ? .caption2 : .caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.leading)
                .lineLimit(compact ? 4 : 6)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(compact ? 10 : 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color(.secondarySystemBackground))
    }
}

/// One load path for every library cell. A cell's task lives only while the
/// cell is on screen, so retrying here never spends work on rows the reader
/// scrolled past, and a transient miss no longer leaves a blank tile forever.
@MainActor
private enum VaultCellThumbnailLoader {
    static func cached(for entry: VaultEntry, model: VaultViewModel, maxPixelSize: Int) -> UIImage? {
        let current = model.entry(withID: entry.id) ?? entry
        return VaultImageLoader.displayedThumbnail(
            entryID: current.id,
            thumbnailBlobName: current.thumbnailBlobName,
            maxPixelSize: maxPixelSize
        )
    }

    static func load(
        entry: VaultEntry,
        model: VaultViewModel,
        maxPixelSize: Int,
        quickLookSize: CGSize,
        scale: CGFloat
    ) async -> UIImage? {
        let first = model.entry(withID: entry.id) ?? entry
        guard !first.isSecureNote, !first.isMarkdownFile else { return nil }
        var image = await loadOnce(first, model: model, maxPixelSize: maxPixelSize, quickLookSize: quickLookSize, scale: scale)
        if first.kind == .link, !model.entryIsInHiddenFolder(first) || model.allowsHiddenLinkPreviewFetch, !Task.isCancelled {
            await model.enrichLinkMetadataIfNeeded(for: first)
        }
        var attempt = 0
        while image == nil, !Task.isCancelled {
            let current = model.entry(withID: entry.id) ?? entry
            guard attempt < (current.thumbnailBlobName == nil ? 1 : 6) else { break }
            // Enrichment that just produced a derivative loads at once; any
            // other miss waits for iCloud or a cleared cache to settle.
            if attempt > 0 || current.thumbnailBlobName == first.thumbnailBlobName {
                do { try await Task.sleep(for: .seconds(min(15, 2 << attempt))) } catch { break }
            }
            attempt += 1
            image = await loadOnce(
                model.entry(withID: entry.id) ?? current,
                model: model,
                maxPixelSize: maxPixelSize,
                quickLookSize: quickLookSize,
                scale: scale
            )
        }
        return image
    }

    private static func loadOnce(
        _ entry: VaultEntry,
        model: VaultViewModel,
        maxPixelSize: Int,
        quickLookSize: CGSize,
        scale: CGFloat
    ) async -> UIImage? {
        guard let url = await model.thumbnailURL(for: entry, allowsCloudHydration: true),
              !Task.isCancelled else { return nil }
        // Encrypted derivatives are JPEGs whatever the source format, so the
        // direct decode is the normal path; Quick Look is only a fallback.
        var image = await VaultImageLoader.thumbnailImage(at: url, maxPixelSize: maxPixelSize)
        if image == nil {
            let request = QLThumbnailGenerator.Request(
                fileAt: url,
                size: quickLookSize,
                scale: scale,
                representationTypes: .thumbnail
            )
            image = try? await QLThumbnailGenerator.shared.generateBestRepresentation(for: request).uiImage
        }
        if let image {
            VaultImageLoader.storeDisplayedThumbnail(
                image,
                entryID: entry.id,
                thumbnailBlobName: entry.thumbnailBlobName,
                maxPixelSize: maxPixelSize
            )
        }
        return image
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
    var compact: Bool = false
    @State private var thumbnail: UIImage?
    @State private var isCloudOnly = false
    @State private var isOnScreen = false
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
        VStack(alignment: .leading, spacing: compact ? 5 : 8) {
                ZStack {
                    Rectangle()
                        .fill(Color(.secondarySystemFill))
                        .overlay {
                            if entry.isSecureNote || entry.isMarkdownFile {
                                VaultNoteCardPreview(text: entry.homeNotePreview, compact: compact)
                            } else if let thumbnail = thumbnail ?? VaultCellThumbnailLoader.cached(for: entry, model: model, maxPixelSize: 512) {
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
                .clipShape(RoundedRectangle(cornerRadius: compact ? 14 : 13))
                if compact {
                    Text(entry.linkTitle ?? entry.bookTitle ?? entry.originalName)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, minHeight: StorageGridMetrics.compactMetadataHeight, maxHeight: StorageGridMetrics.compactMetadataHeight, alignment: .topLeading)
                        .clipped()
                } else {
                    VStack(alignment: .leading, spacing: 1) {
                        HStack(spacing: 5) {
                            Text(entry.linkTitle ?? entry.bookTitle ?? entry.originalName)
                                .lineLimit(entry.kind == .link || isReadingItem ? 1 : 2)
                            if entry.favorite {
                                Image(systemName: "star.fill")
                                    .font(.caption2)
                                    .foregroundStyle(Color.yellow)
                            }
                        }
                        if (entry.kind == .link || entry.isSocialPostArchive), let subtitle = entry.linkSubtitle {
                            Text(subtitle).font(.caption2).foregroundStyle(.secondary).lineLimit(2)
                        }
                        if entry.isBitcoinWallet {
                            BitcoinWalletBalanceSummary(walletID: entry.id)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        } else if isReadingItem {
                            if let chapter = entry.bookChapter {
                                Text("Chapter \(chapter.formatted())")
                                    .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                            }
                            Text(readingProgressLabel)
                                .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                        } else {
                            Text(entry.kind == .link ? entry.originalName : entry.displaySize)
                                .font(.caption2).foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                    .font(.caption.weight(.semibold)).foregroundStyle(.primary)
                                        .frame(maxWidth: .infinity, minHeight: StorageGridMetrics.metadataHeight, maxHeight: StorageGridMetrics.metadataHeight, alignment: .topLeading)
                    .clipped()
                }
            }
            .frame(maxWidth: .infinity, alignment: .topLeading)
        // A completed tap opens/selects the item. Unlike a full-cell Button,
        // this waits for the scroll view's pan recognizer to fail first.
        .contentShape(.interaction, Rectangle())
        .onTapGesture(perform: open)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { open() }
        .vaultTrackOnScreen($isOnScreen)
        .task(id: "\(entry.id.uuidString)-\(entry.thumbnailBlobName ?? "missing")-\(isOnScreen)", priority: .userInitiated) {
            guard isOnScreen else { return }
            await loadThumbnail()
        }
        .onDisappear { model.cancelThumbnailBackfill(for: entry.id) }
        .onChange(of: isOnScreen) { _, isVisible in
            if isVisible { model.renewThumbnailBackfill(for: entry.id) } else { model.cancelThumbnailBackfill(for: entry.id) }
        }
    }

    private func loadThumbnail() async {
        if let cached = VaultCellThumbnailLoader.cached(for: entry, model: model, maxPixelSize: 512) {
            thumbnail = cached
        } else {
            model.prefetchThumbnails(near: entry.id)
            if let image = await VaultCellThumbnailLoader.load(
                entry: entry,
                model: model,
                maxPixelSize: 512,
                quickLookSize: CGSize(width: 768, height: 768),
                scale: displayScale
            ) {
                thumbnail = image
            }
        }
        guard !Task.isCancelled else { return }
        let current = model.entry(withID: entry.id) ?? entry
        isCloudOnly = model.entryIsInHiddenFolder(current)
            ? current.offloadedToCloud
            : !(await model.isEntryAvailableLocally(current))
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
    @State private var isOnScreen = false
    private var isReadingItem: Bool { entry.kind == .comic || entry.kind == .ebook || entry.contentType.conforms(to: .pdf) }
    private var readPercent: Int? {
        guard let total = entry.pageCount, total > 0, let page = entry.lastPageIndex else { return nil }
        return min(100, Int((Double(page + 1) / Double(total) * 100).rounded()))
    }

    var body: some View {
        HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 10).fill(Color(.secondarySystemFill))
                    if let thumbnail = thumbnail ?? VaultCellThumbnailLoader.cached(for: entry, model: model, maxPixelSize: 256) {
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
                    HStack(spacing: 5) {
                        Text(entry.linkTitle ?? entry.bookTitle ?? entry.originalName)
                            .lineLimit(entry.kind == .link ? 1 : 2)
                            .foregroundStyle(.primary)
                        if entry.favorite {
                            Image(systemName: "star.fill")
                                .font(.caption)
                                .foregroundStyle(Color.yellow)
                                .accessibilityHidden(true)
                        }
                    }
                    if let preview = entry.homeNotePreview {
                        Text(preview).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    } else if (entry.kind == .link || entry.isSocialPostArchive), let subtitle = entry.linkSubtitle {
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
                        } else if entry.isBitcoinWallet {
                            BitcoinWalletBalanceSummary(walletID: entry.id)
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
        .vaultTrackOnScreen($isOnScreen)
        // Identity-keyed, but gated on actual visibility: lazy stacks
        // instantiate rows just beyond the viewport, and without the gate a
        // fast scroll decrypts rows the reader never sees while on-screen
        // rows wait behind them.
        .task(
            id: "\(entry.id.uuidString)-\(entry.thumbnailBlobName ?? "missing")-\(isOnScreen)",
            priority: .userInitiated
        ) {
            guard isOnScreen else { return }
            await loadThumbnail()
        }
        .onDisappear {
            model.cancelThumbnailBackfill(for: entry.id)
        }
        .onChange(of: isOnScreen) { _, isVisible in
            if isVisible { model.renewThumbnailBackfill(for: entry.id) } else { model.cancelThumbnailBackfill(for: entry.id) }
        }
    }

    private func loadThumbnail() async {
        if let cached = VaultCellThumbnailLoader.cached(for: entry, model: model, maxPixelSize: 256) {
            thumbnail = cached
        } else {
            model.prefetchThumbnails(near: entry.id)
            if let image = await VaultCellThumbnailLoader.load(
                entry: entry,
                model: model,
                maxPixelSize: 256,
                quickLookSize: CGSize(width: 168, height: 168),
                scale: displayScale
            ) {
                thumbnail = image
            }
        }
        guard !Task.isCancelled else { return }
        let current = model.entry(withID: entry.id) ?? entry
        isCloudOnly = model.entryIsInHiddenFolder(current)
            ? current.offloadedToCloud
            : !(await model.isEntryAvailableLocally(current))
    }
}

private struct VaultRecentRow: View {
    @Environment(\.displayScale) private var displayScale
    let model: VaultViewModel
    @ObservedObject var syncState: VaultEntrySyncState
    let entry: VaultEntry
    let open: () -> Void
    @State private var thumbnail: UIImage?
    @State private var isCloudOnly = false

    private var isReadingItem: Bool { entry.kind == .comic || entry.kind == .ebook || entry.contentType.conforms(to: .pdf) }
    private var readPercent: Int? {
        guard let total = entry.pageCount, total > 0, let page = entry.lastPageIndex else { return nil }
        return min(100, Int((Double(page + 1) / Double(total) * 100).rounded()))
    }

    var body: some View {
        Button(action: open) {
            HStack(spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: 10).fill(Color(.secondarySystemFill))
                    if let thumbnail = thumbnail ?? VaultCellThumbnailLoader.cached(for: entry, model: model, maxPixelSize: 256) {
                        Image(uiImage: thumbnail).resizable().scaledToFill()
                    } else {
                        Image(systemName: entry.displaySystemImage).foregroundStyle(.secondary)
                    }
                    if syncState.syncingEntryIDs.contains(entry.id) {
                        ProgressView().tint(.white).padding(6).background(.black.opacity(0.5), in: Circle())
                    }
                }
                .frame(width: 56, height: 56)
                .clipShape(RoundedRectangle(cornerRadius: 10))

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 4) {
                        Text(entry.linkTitle ?? entry.bookTitle ?? entry.originalName)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        if entry.favorite {
                            Image(systemName: "star.fill")
                                .font(.caption2)
                                .foregroundStyle(Color.yellow)
                                .accessibilityHidden(true)
                        }
                    }
                    if let preview = entry.homeNotePreview {
                        Text(preview)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    } else if entry.isBitcoinWallet {
                        BitcoinWalletBalanceSummary(walletID: entry.id)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    } else {
                        Text(entry.displaySize + "  ·  " + entry.importedAt.formatted(date: .abbreviated, time: .omitted))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    if isReadingItem, let percent = readPercent {
                        Text("\(percent)% read")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    } else if isCloudOnly {
                        Text("Cloud only")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                Image(systemName: "chevron.right")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
            .padding(.vertical, 8)
            .padding(.horizontal, 8)
            .glassEffect(.regular, in: .rect(cornerRadius: 16))
            .contentShape(Rectangle())
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isButton)
            .accessibilityLabel("\(entry.linkTitle ?? entry.originalName)\(entry.favorite ? ", favorite" : "")\(entry.homeNotePreview.map { ", " + $0 } ?? "")")
            .accessibilityHint("Opens \(entry.originalName)")
            .accessibilityAction { open() }
        }
        .buttonStyle(.plain)
        .task(id: "\(entry.id.uuidString)-\(entry.thumbnailBlobName ?? "missing")", priority: .userInitiated) {
            await loadThumbnail()
        }
        .onDisappear {
            model.cancelThumbnailBackfill(for: entry.id)
        }
    }

    private func loadThumbnail() async {
        if let cached = VaultCellThumbnailLoader.cached(for: entry, model: model, maxPixelSize: 256) {
            thumbnail = cached
        } else {
            if let image = await VaultCellThumbnailLoader.load(
                entry: entry,
                model: model,
                maxPixelSize: 256,
                quickLookSize: CGSize(width: 168, height: 168),
                scale: displayScale
            ) {
                thumbnail = image
            }
        }
        guard !Task.isCancelled else { return }
        let current = model.entry(withID: entry.id) ?? entry
        isCloudOnly = !(await model.isEntryAvailableLocally(current))
    }
}

private struct VaultRecentMangaRow: View {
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
            HStack(spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: 10).fill(Color(.secondarySystemFill))
                    if let cover {
                        Image(uiImage: cover).resizable().scaledToFill()
                    } else {
                        Image(systemName: "books.vertical.fill").foregroundStyle(.secondary)
                    }
                }
                .frame(width: 56, height: 56)
                .clipShape(RoundedRectangle(cornerRadius: 10))

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 4) {
                        Text(folder.name)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        if folder.favorite {
                            Image(systemName: "star.fill")
                                .font(.caption2)
                                .foregroundStyle(Color.yellow)
                                .accessibilityHidden(true)
                        }
                    }
                    Text("\(chapters.count) ch  ·  \(totalSize)  ·  \(percent)% read")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                Image(systemName: "chevron.right")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
            .padding(.vertical, 8)
            .padding(.horizontal, 8)
            .glassEffect(.regular, in: .rect(cornerRadius: 16))
            .contentShape(Rectangle())
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isButton)
            .accessibilityLabel("\(folder.name)\(folder.favorite ? ", favorite" : "")")
            .accessibilityHint("Opens \(folder.name)")
            .accessibilityAction { open() }
        }
        .buttonStyle(.plain)
        .task(id: "\(folder.id.uuidString)-\(chapters.map { $0.thumbnailBlobName ?? "missing" }.joined(separator: "|"))", priority: .userInitiated) {
            if let custom = await model.folderCoverURL(for: folder) {
                cover = await VaultImageLoader.thumbnailImage(at: custom)
                return
            }
            guard let first = chapters.sorted(by: { ($0.bookChapter ?? .greatestFiniteMagnitude) < ($1.bookChapter ?? .greatestFiniteMagnitude) }).first,
                  let url = await model.thumbnailURL(for: first) else { return }
            cover = await VaultImageLoader.thumbnailImage(at: url)
        }
    }
}

private struct NotificationsButton: View {
    @ObservedObject var transferState: VaultEntryTransferState
    let open: () -> Void

    var body: some View {
        Button(action: open) {
            Image(systemName: transferState.operations.isEmpty ? "bell" : "bell.badge")
                .symbolRenderingMode(.palette)
                .foregroundStyle(transferState.operations.contains(where: \.isError) ? Color.red : Color.accentColor, Color.primary)
        }
        .accessibilityLabel("Notifications")
        .accessibilityValue(transferState.operations.isEmpty ? "No notifications" : "\(transferState.notificationGroups.count) groups, \(transferState.activeOperationCount) running")
    }
}

private typealias ItemPreviewSource = VaultEntryTransferState.Operation.ItemPreview

private struct OperationsLogSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var transferState: VaultEntryTransferState
    @State private var expansionOverrides: [UUID: Bool] = [:]

    var body: some View {
        NavigationStack {
            List {
                if transferState.operations.isEmpty {
                    ContentUnavailableView("All caught up", systemImage: "bell", description: Text("Import progress and updates will appear here."))
                        .listRowBackground(Color.clear)
                }
                let groups = transferState.notificationGroups
                if groups.contains(where: \.isActive) {
                    Section {
                        ForEach(groups.filter(\.isActive)) { group in
                            notificationGroup(group)
                        }
                    } header: {
                        HStack {
                            Text("In progress")
                            Spacer()
                            if transferState.operations.contains(where: { transferState.canCancel($0.id) }) {
                                Button("Cancel All", role: .destructive) { transferState.cancelAll() }
                                    .textCase(nil)
                            }
                        }
                    }
                }
                if groups.contains(where: { !$0.isActive }) {
                    Section("Recent") {
                        ForEach(groups.filter { !$0.isActive }) { group in
                            notificationGroup(group)
                        }
                    }
                }
                if !transferState.cancelledOperationKeys.isEmpty {
                    Section {
                        Button("Resume Paused Work") { transferState.resumeAllSuppressed() }
                    } footer: {
                        Text("Cancelled background work stays paused until you resume it.")
                    }
                }
            }
            .navigationTitle("Notifications")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Clear") { transferState.clearCompleted() }
                        .disabled(!transferState.operations.contains { !$0.isActive })
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func notificationGroup(_ group: VaultEntryTransferState.NotificationGroup) -> some View {
        DisclosureGroup(isExpanded: expansionBinding(for: group)) {
            ForEach(group.operations.reversed()) { operation in
                HStack(alignment: .top, spacing: 12) {
                    OperationItemThumbnail(
                        preview: operation.previewURL.map { $0.isFileURL ? ItemPreviewSource.file($0) : ItemPreviewSource.remote($0) },
                        fallbackSystemImage: operation.systemImage,
                        size: 54
                    )
                    VStack(alignment: .leading, spacing: 5) {
                        Text(operation.label).font(.subheadline.weight(.medium))
                            .foregroundStyle(operation.isError ? .red : .primary)
                        if let name = operation.currentItemName, operation.items.isEmpty {
                            Text(name).font(.caption).lineLimit(2)
                        }
                        if !operation.detail.isEmpty {
                            Text(operation.detail).font(.caption).foregroundStyle(.secondary)
                        }
                        if operation.isActive {
                            if let progress = operation.progress {
                                ProgressView(value: progress)
                            } else {
                                ProgressView().controlSize(.small)
                            }
                        }
                        Text(operation.timestamp, style: .time).font(.caption2).foregroundStyle(.tertiary)
                    }
                    Spacer(minLength: 0)
                    if transferState.canCancel(operation.id) {
                        Button(role: .destructive) { transferState.cancel(operation.id) } label: {
                            Image(systemName: "xmark.circle.fill")
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("Cancel \(operation.label)")
                    }
                }
                .padding(.vertical, 4)
            }
            ForEach(group.operations.flatMap { operation in operation.items.map { OperationItemEntry(operation: operation, item: $0) } }) { entry in
                operationItemRow(operation: entry.operation, item: entry.item)
            }
        } label: {
            VStack(alignment: .leading, spacing: 8) {
                Label(group.title, systemImage: group.failureCount > 0 ? "exclamationmark.circle" : (group.isActive ? "arrow.down.circle" : "checkmark.circle"))
                    .font(.headline)
                Text(group.summary).font(.caption).foregroundStyle(.secondary)
                if let current = group.operations.last(where: \.isActive) {
                    Text(current.currentItemName ?? current.label).font(.subheadline).lineLimit(1)
                    if !current.detail.isEmpty {
                        Text(current.detail).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    }
                    if let progress = group.progress {
                        ProgressView(value: progress)
                    } else {
                        ProgressView().controlSize(.small)
                    }
                }
            }
            .padding(.vertical, 6)
        }
    }

    /// Running work opens by default so its progress and cancel control are
    /// visible without a tap; finished work stays collapsed.
    private func expansionBinding(for group: VaultEntryTransferState.NotificationGroup) -> Binding<Bool> {
        Binding(
            get: { expansionOverrides[group.id] ?? group.isActive },
            set: { expansionOverrides[group.id] = $0 }
        )
    }

    private func operationItemRow(operation: VaultEntryTransferState.Operation, item: VaultEntryTransferState.Operation.Item) -> some View {
        HStack(spacing: 12) {
            OperationItemThumbnail(
                preview: item.preview,
                fallbackSystemImage: item.kind == "Video" ? "video.fill" : (item.kind == nil ? operation.systemImage : "photo"),
                size: 40
            )
            VStack(alignment: .leading, spacing: 2) {
                Text(item.name)
                    .font(.caption.weight(.medium))
                    .lineLimit(2)
                Text(item.statusSummary)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            operationItemStatus(operation: operation, item: item)
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private func operationItemStatus(operation: VaultEntryTransferState.Operation, item: VaultEntryTransferState.Operation.Item) -> some View {
        switch item.state {
        case .queued:
            HStack(spacing: 8) {
                Text("Queued")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                if transferState.canCancelItem(operation.id, item.id) {
                    Button(role: .destructive) { transferState.cancelItem(operation.id, item.id) } label: {
                        Image(systemName: "xmark.circle")
                            .font(.body)
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Cancel \(item.name)")
                }
            }
        case .running:
            ProgressView()
                .controlSize(.small)
        case .completed:
            Image(systemName: "checkmark.circle.fill")
                .font(.caption)
                .foregroundStyle(.green)
                .accessibilityLabel("Imported")
        case .failed:
            Image(systemName: "exclamationmark.circle.fill")
                .font(.caption)
                .foregroundStyle(.red)
                .accessibilityLabel("Failed")
        case .cancelled:
            Image(systemName: "minus.circle")
                .font(.caption)
                .foregroundStyle(.tertiary)
                .accessibilityLabel("Skipped")
        }
    }
}

/// Pairs an operation with one of its items so ForEach can flatten item rows
/// into the group's disclosure content.
private struct OperationItemEntry: Identifiable {
    let operation: VaultEntryTransferState.Operation
    let item: VaultEntryTransferState.Operation.Item
    var id: UUID { item.id }
}

private struct OperationItemThumbnail: View {
    @Environment(\.displayScale) private var displayScale
    let preview: VaultEntryTransferState.Operation.ItemPreview?
    let fallbackSystemImage: String
    var size: CGFloat = 40
    @State private var localImage: UIImage?
    @State private var isOnScreen = false

    init(preview: VaultEntryTransferState.Operation.ItemPreview?, fallbackSystemImage: String, size: CGFloat) {
        self.preview = preview
        self.fallbackSystemImage = fallbackSystemImage
        self.size = size
    }

    var body: some View {
        Group {
            if let localImage {
                Image(uiImage: localImage)
                    .resizable()
                    .scaledToFill()
            } else if isOnScreen, case .remote(let url) = preview {
                AsyncImage(url: url) { phase in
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
        .frame(width: size, height: size)
        .background(.quaternary, in: RoundedRectangle(cornerRadius: size * 0.185, style: .continuous))
        .clipShape(RoundedRectangle(cornerRadius: size * 0.185, style: .continuous))
        .vaultTrackOnScreen($isOnScreen)
        .task(id: "\(String(describing: preview))-\(isOnScreen)") {
            guard isOnScreen else { return }
            localImage = nil
            switch preview {
            case .file(let url):
                let pixelSize = max(1, Int((size * displayScale).rounded(.up)))
                if let image = await VaultImageLoader.thumbnailImage(at: url, maxPixelSize: pixelSize) {
                    localImage = image
                    return
                }
                let request = QLThumbnailGenerator.Request(
                    fileAt: url,
                    size: CGSize(width: size * 2, height: size * 2),
                    scale: displayScale,
                    representationTypes: .thumbnail
                )
                localImage = try? await QLThumbnailGenerator.shared.generateBestRepresentation(for: request).uiImage
            case .photoAsset(let identifier):
                localImage = await Self.photoLibraryThumbnail(identifier: identifier, pointSize: size, scale: displayScale)
            case .remote, .none:
                break
            }
        }
        .onChange(of: isOnScreen) { _, isVisible in
            if !isVisible { localImage = nil }
        }
    }

    private var fallback: some View {
        Image(systemName: fallbackSystemImage)
            .font(size > 48 ? .title2 : .headline)
            .foregroundStyle(.secondary)
    }

    private static func photoLibraryThumbnail(identifier: String, pointSize: CGFloat, scale: CGFloat) async -> UIImage? {
        await withCheckedContinuation { continuation in
            guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [identifier], options: nil).firstObject else {
                continuation.resume(returning: nil)
                return
            }
            let options = PHImageRequestOptions()
            options.deliveryMode = .fastFormat
            options.isNetworkAccessAllowed = false
            var didResume = false
            PHImageManager.default().requestImage(
                for: asset,
                targetSize: CGSize(width: pointSize * scale, height: pointSize * scale),
                contentMode: .aspectFill,
                options: options
            ) { image, info in
                let isDegraded = (info?[PHImageResultIsDegradedKey] as? Bool) ?? false
                guard !didResume, !isDegraded || image != nil else { return }
                didResume = true
                continuation.resume(returning: image)
            }
        }
    }
}

#Preview {
    NavigationStack { VaultHomeView(model: VaultViewModel(), isImportingDocuments: .constant(false), isImportingMangaFolder: .constant(false)) }
}
