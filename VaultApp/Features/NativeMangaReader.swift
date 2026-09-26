import Photos
import SwiftUI
import UIKit

private enum MangaReadingDirection: String, CaseIterable, Identifiable {
    case leftToRight, rightToLeft
    var id: String { rawValue }
    var title: String { self == .leftToRight ? "Left to Right" : "Right to Left" }
}

private enum MangaReadingMode: String, CaseIterable, Identifiable {
    case paged, vertical
    var id: String { rawValue }
    var title: String { self == .paged ? "Paged" : "Continuous Vertical" }
}

private enum MangaFitMode: String, CaseIterable, Identifiable {
    case page, width, original, spread
    var id: String { rawValue }
    var title: String {
        switch self { case .page: "Fit Page"; case .width: "Fit Width"; case .original: "Original Size"; case .spread: "Two-Page Spread" }
    }
}

private enum MangaAppearance: String, CaseIterable, Identifiable {
    case black, dimmed, white
    var id: String { rawValue }
    var title: String { rawValue.capitalized }
    var color: Color { self == .white ? .white : (self == .dimmed ? Color(white: 0.07) : .black) }
}

private struct MangaReaderPosition: Identifiable, Hashable {
    let entry: VaultEntry
    let pages: [Int]?
    var id: String {
        guard let pages else { return "\(entry.id.uuidString)-cover" }
        return "\(entry.id.uuidString)-pages-\(pages.map(String.init).joined(separator: "-"))"
    }
    var lastPage: Int? { pages?.last }
}

enum MangaReaderLogic {
    struct ChapterProgress {
        let lastPage: Int?
        let pageCount: Int?
        let completed: Bool
        let lastRead: Date?
    }

    static func pageGroups(pageCount: Int, spread: Bool) -> [[Int]] {
        guard pageCount > 0 else { return [] }
        return spread ? stride(from: 0, to: pageCount, by: 2).map { Array($0..<min($0 + 2, pageCount)) } : (0..<pageCount).map { [$0] }
    }
    static func steppedIndex(current: Int, delta: Int, count: Int) -> Int {
        guard count > 0 else { return 0 }
        return min(max(0, current + delta), count - 1)
    }
    static func resumePageGroup(savedPage: Int?, pageCount: Int, spread: Bool) -> [Int] {
        guard pageCount > 0 else { return [] }
        let page = min(max(0, savedPage ?? 0), pageCount - 1)
        let first = spread ? (page / 2) * 2 : page
        return spread ? Array(first..<min(first + 2, pageCount)) : [first]
    }

    struct PrefetchBudget: Equatable {
        let decodedAhead: Int
        let decodedBehind: Int
        let extractedAhead: Int
        let retainedBehind: Int
    }

    static func prefetchBudget(maxPixelSize: Int, decodedCostLimit: Int, constrained: Bool) -> PrefetchBudget {
        let pageBytes = max(1, Int(Double(maxPixelSize * maxPixelSize) * 2.64))
        let capacity = decodedCostLimit / pageBytes
        let behind = constrained ? 1 : 2
        let ahead = min(constrained ? 3 : 16, max(2, (capacity - behind - 1) * 3 / 4))
        return PrefetchBudget(
            decodedAhead: ahead,
            decodedBehind: behind,
            extractedAhead: constrained ? 24 : 100,
            retainedBehind: 20
        )
    }

    static var isResourceConstrained: Bool {
        let info = ProcessInfo.processInfo
        return info.isLowPowerModeEnabled || info.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue
    }

    static func prefetchPageIndexes(around page: Int, pageCount: Int, ahead: Int = 6, behind: Int = 1) -> [Int] {
        pageIndexes(around: page, pageCount: pageCount, ahead: ahead, behind: behind)
    }

    static func extractedPrefetchPageIndexes(around page: Int, pageCount: Int, ahead: Int = 40, behind: Int = 4) -> [Int] {
        pageIndexes(around: page, pageCount: pageCount, ahead: ahead, behind: behind)
    }

    private static func pageIndexes(around page: Int, pageCount: Int, ahead: Int, behind: Int) -> [Int] {
        let forward = (0..<max(0, ahead)).map { page + $0 + 1 }
        let backward = (0..<max(0, behind)).map { page - $0 - 1 }
        return (forward + backward).filter { $0 >= 0 && $0 < pageCount }
    }

    static func resumeChapterIndex(_ chapters: [ChapterProgress]) -> Int? {
        guard !chapters.isEmpty else { return nil }

        // A partially read chapter is the strongest resume signal, even when a
        // bulk "mark previous as read" action gave completed chapters newer dates.
        let partial = chapters.enumerated().filter { _, chapter in
            guard let page = chapter.lastPage else { return false }
            guard let total = chapter.pageCount, total > 0 else { return true }
            return page + 1 < total
        }
        if let best = partial.max(by: { lhs, rhs in
            let lhsDate = lhs.element.lastRead ?? .distantPast
            let rhsDate = rhs.element.lastRead ?? .distantPast
            return lhsDate == rhsDate ? lhs.offset < rhs.offset : lhsDate < rhsDate
        }) {
            return best.offset
        }

        // "Mark this and previous as read" establishes an explicit resume
        // boundary. Reopen the highest completed chapter at its saved final
        // page instead of jumping to chapter one or advancing past the boundary.
        if let completed = chapters.lastIndex(where: { $0.completed && $0.lastPage != nil }) {
            return completed
        }

        // A brand-new series has no completed boundary, so begin at its first
        // untouched chapter.
        if let unread = chapters.firstIndex(where: { $0.lastPage == nil && !$0.completed }) {
            return unread
        }
        return chapters.lastIndex(where: { $0.lastPage != nil || $0.completed }) ?? 0
    }
}

struct ComicReaderView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var model: VaultViewModel
    let request: ReaderRequest

    @AppStorage("manga.direction") private var directionRaw = MangaReadingDirection.leftToRight.rawValue
    @AppStorage("manga.mode") private var modeRaw = MangaReadingMode.paged.rawValue
    @AppStorage("manga.fit") private var fitRaw = MangaFitMode.page.rawValue
    @AppStorage("manga.appearance") private var appearanceRaw = MangaAppearance.black.rawValue
    @AppStorage("manga.keepAwake") private var keepAwake = true
    @AppStorage("manga.brightness") private var preferredBrightness = 0.65
    @AppStorage("manga.autoHideControls") private var autoHideControls = true
    @AppStorage(MangaReadingActivityController.enabledDefaultsKey) private var liveActivityEnabled = true
    @Environment(\.scenePhase) private var scenePhase

    @State private var selectedID: String?
    @State private var controlsVisible = true
    @State private var zoomRequest: MangaZoomRequest?
    @State private var controlsGeneration = 0
    @State private var showChapters = false
    @State private var showQuickJump = false
    @State private var showSettings = false
    @State private var sharePage: MangaSharePage?
    @State private var sessionStarted = Date()
    @State private var timedEntryID: UUID?
    @State private var readingStateSaveTask: Task<Void, Never>?
    @State private var unsavedProgress: (entryID: UUID, page: Int)?
    @State private var prefetchTask: Task<Void, Never>?
    @State private var bufferAnchorEntryID: UUID?
    @State private var bufferAnchorPage = -100
    @State private var bufferedPageCount = 0
    @State private var isBuffering = false

    private let chapterSnapshot: [VaultEntry]
    private let pagePositions: [MangaReaderPosition]
    private let spreadPositions: [MangaReaderPosition]
    private let reversedPagePositions: [MangaReaderPosition]
    private let reversedSpreadPositions: [MangaReaderPosition]
    private let pageIndexByID: [String: Int]
    private let spreadIndexByID: [String: Int]

    init(model: VaultViewModel, request: ReaderRequest) {
        self.model = model
        self.request = request
        let chapters = model.manifest.entries
            .filter { $0.folderID == request.entry.folderID && $0.deletedAt == nil && $0.kind == .comic }
            .sorted {
                let lhs = $0.bookChapter ?? $0.bookVolume ?? .greatestFiniteMagnitude
                let rhs = $1.bookChapter ?? $1.bookVolume ?? .greatestFiniteMagnitude
                return lhs == rhs
                    ? $0.originalName.localizedStandardCompare($1.originalName) == .orderedAscending
                    : lhs < rhs
            }
        chapterSnapshot = chapters
        let pages = chapters.flatMap { chapter in
            MangaReaderLogic.pageGroups(pageCount: chapter.pageCount ?? 0, spread: false)
                .map { MangaReaderPosition(entry: chapter, pages: $0) }
        }
        let spreads = chapters.flatMap { chapter in
            MangaReaderLogic.pageGroups(pageCount: chapter.pageCount ?? 0, spread: true)
                .map { MangaReaderPosition(entry: chapter, pages: $0) }
        }
        pagePositions = pages
        spreadPositions = spreads
        reversedPagePositions = Array(pages.reversed())
        reversedSpreadPositions = Array(spreads.reversed())
        // Position ids resolve through dictionaries: the linear scans they
        // replaced ran per body evaluation and once per slider tick while
        // scrubbing a series with tens of thousands of pages.
        pageIndexByID = Dictionary(pages.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { first, _ in first })
        spreadIndexByID = Dictionary(spreads.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { first, _ in first })
        let usesSpread = UserDefaults.standard.string(forKey: "manga.fit") == MangaFitMode.spread.rawValue
        let resumePages = MangaReaderLogic.resumePageGroup(savedPage: request.entry.lastPageIndex, pageCount: request.entry.pageCount ?? 0, spread: usesSpread)
        _selectedID = State(initialValue: "\(request.entry.id.uuidString)-pages-\(resumePages.map(String.init).joined(separator: "-"))")
    }

    private var direction: MangaReadingDirection { MangaReadingDirection(rawValue: directionRaw) ?? .leftToRight }
    private var mode: MangaReadingMode { MangaReadingMode(rawValue: modeRaw) ?? .paged }
    private var fit: MangaFitMode { MangaFitMode(rawValue: fitRaw) ?? .page }
    private var appearance: MangaAppearance {
        let chosen = MangaAppearance(rawValue: appearanceRaw) ?? .black
        return chosen == .black && activeScreen?.traitCollection.userInterfaceStyle == .light ? .white : chosen
    }
    private var activeScreen: UIScreen? {
        UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.screen }.first
    }
    private var chapters: [VaultEntry] { chapterSnapshot }
    private var logicalPositions: [MangaReaderPosition] { fit == .spread ? spreadPositions : pagePositions }
    private var displayPositions: [MangaReaderPosition] {
        guard direction == .rightToLeft && mode == .paged else { return logicalPositions }
        return fit == .spread ? reversedSpreadPositions : reversedPagePositions
    }
    private var currentIndexByID: [String: Int] { fit == .spread ? spreadIndexByID : pageIndexByID }
    private var current: MangaReaderPosition? {
        guard let id = selectedID, let index = currentIndexByID[id], logicalPositions.indices.contains(index) else { return nil }
        return logicalPositions[index]
    }
    private var currentEntry: VaultEntry? { current.flatMap { model.entry(withID: $0.entry.id) ?? $0.entry } }
    private var logicalIndex: Int {
        guard let id = selectedID else { return 0 }
        return currentIndexByID[id] ?? 0
    }
    private var pagePixelSize: Int { VaultImageLoader.recommendedMangaPagePixelSize(for: activeScreen, vertical: mode == .vertical) }
    private var bufferStatus: String { isBuffering ? "Preparing nearby pages…" : "\(bufferedPageCount)-page runway ready" }

    var body: some View {
        NavigationStack {
            ZStack {
                appearance.color.ignoresSafeArea()
                readerContent
                    .environment(\.mangaZoomRequest, zoomRequest)
                    .contentShape(Rectangle())
                    .gesture(SpatialTapGesture(count: 2, coordinateSpace: .global).onEnded { zoomRequest = MangaZoomRequest(location: $0.location) }, including: mode == .vertical ? .subviews : .all)
                    .onTapGesture { setControlsVisible(!autoHideControls || !controlsVisible) }
                if controlsVisible { floatingChrome.transition(.opacity) }
            }
            .toolbarVisibility(.hidden, for: .navigationBar)
            .persistentSystemOverlays(controlsVisible ? .visible : .hidden)
        }
        .preferredColorScheme(appearance == .white ? .light : .dark)
        .sheet(isPresented: $showChapters) { MangaChapterNavigator(model: model, chapters: chapters, select: selectChapter) }
        .sheet(isPresented: $showQuickJump) {
            MangaQuickJumpSheet(
                model: model,
                chapters: chapters,
                currentEntryID: current?.entry.id,
                currentPage: current?.lastPage,
                rightToLeft: direction == .rightToLeft,
                select: selectChapter,
                showAllChapters: { showQuickJump = false; showChapters = true }
            )
            .presentationDetents([.height(340), .large])
            .presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $showSettings) { settingsSheet }
        .sheet(item: $sharePage) { MangaPageActivitySheet(url: $0.url) }
        .onChange(of: selectedID) { _, _ in positionChanged() }
        .onChange(of: scenePhase) { _, phase in if phase != .active { saveUnsavedProgress() } }
        .onChange(of: autoHideControls) { _, enabled in if enabled { scheduleAutoHide() } }
        .onChange(of: controlsGeneration) { _, generation in
            Task {
                try? await Task.sleep(for: .seconds(3.5))
                if autoHideControls, controlsGeneration == generation { withAnimation(.easeOut(duration: 0.22)) { controlsVisible = false } }
            }
        }
        .onAppear {
            timedEntryID = current?.entry.id
            sessionStarted = Date()
            UIApplication.shared.isIdleTimerDisabled = keepAwake
            scheduleAutoHide()
            prefetchCurrentPosition()
            publishLiveActivity()
        }
        .onDisappear {
            readingStateSaveTask?.cancel()
            prefetchTask?.cancel()
            saveUnsavedProgress()
            MangaReadingActivityController.shared.end()
            UIApplication.shared.isIdleTimerDisabled = false
            recordElapsedReadingTime()
        }
        .interactiveDismissDisabled()
    }

    @ViewBuilder private var readerContent: some View {
        if mode == .vertical {
            ScrollView(.vertical) {
                LazyVStack(spacing: 18) {
                    ForEach(logicalPositions) { position in
                        MangaReaderPositionView(model: model, position: position, fit: fit, vertical: true, maxPixelSize: pagePixelSize, loadPriority: position.id == selectedID ? .visible : .nearby, continueReading: { continueFromCover(position) })
                            .id(position.id)
                    }
                }
                .scrollTargetLayout()
            }
            .scrollPosition(id: $selectedID, anchor: .top)
            .scrollIndicators(.hidden)
        } else {
            ScrollView(.horizontal) {
                LazyHStack(spacing: 0) {
                    ForEach(displayPositions) { position in
                        MangaReaderPositionView(model: model, position: position, fit: fit, vertical: false, maxPixelSize: pagePixelSize, loadPriority: position.id == selectedID ? .visible : .nearby, continueReading: { continueFromCover(position) })
                            .containerRelativeFrame(.horizontal)
                            .id(position.id)
                    }
                }
                .scrollTargetLayout()
            }
            .scrollPosition(id: $selectedID)
            .scrollTargetBehavior(.paging)
            .scrollBounceBehavior(.basedOnSize)
            .scrollIndicators(.hidden)
        }
    }

    private var floatingChrome: some View {
        VStack(spacing: 0) {
            HStack(alignment: .top) {
                Button { closeReader() } label: { readerControlLabel("chevron.down") }
                    .mangaReaderGlassControl()
                    .accessibilityLabel("Close Reader")
                Spacer()
                VStack(spacing: 2) {
                    Text(currentEntry?.bookSeries ?? request.entry.bookSeries ?? "Manga").font(.headline)
                    Text(currentEntry?.originalName ?? request.entry.originalName).font(.caption).foregroundStyle(.secondary)
                }
                .shadow(color: appearance == .white ? .white : .black, radius: 8)
                Spacer()
                Color.clear.frame(width: 48, height: 48)
            }
            .padding(.horizontal, 16).padding(.top, 8)
            Spacer()
            HStack(alignment: .bottom) {
                GlassEffectContainer(spacing: 12) {
                    HStack(spacing: 12) {
                        Button { step(-1) } label: { readerControlLabel("chevron.left") }
                            .mangaReaderGlassControl().disabled(logicalIndex == 0)
                            .accessibilityLabel("Previous Page")
                        Button { step(1) } label: { readerControlLabel("chevron.right") }
                            .mangaReaderGlassControl().disabled(logicalIndex + 1 >= logicalPositions.count)
                            .accessibilityLabel("Next Page")
                    }
                }
                Spacer()
                Button { showQuickJump = true } label: {
                    Text(progressText)
                        .font(.caption.monospacedDigit())
                        .lineLimit(1)
                        .padding(.horizontal, 13)
                        .frame(height: 48)
                        .contentShape(Capsule())
                        .glassEffect(.regular.interactive(), in: .capsule)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("MangaChapterStatus")
                .accessibilityHint("Shows chapters and pages")
                Spacer()
                readerMenu
            }
            .padding(.horizontal, 16).padding(.bottom, 10)
        }
    }

    private var readerMenu: some View {
        Menu {
            Button { showChapters = true } label: { Label("Chapters", systemImage: "rectangle.stack") }
            Button { toggleBookmark() } label: { Label(isCurrentBookmarked ? "Remove Bookmark" : "Bookmark Page", systemImage: isCurrentBookmarked ? "bookmark.slash" : "bookmark") }
            Button { shareCurrentPage() } label: { Label("Share Page", systemImage: "square.and.arrow.up") }
            Button { saveCurrentPage() } label: { Label("Save to Photos", systemImage: "square.and.arrow.down") }
            Button { copyCurrentPage() } label: { Label("Copy Image", systemImage: "doc.on.doc") }
            Button { reportCurrentPage() } label: { Label(currentIsReported ? "Clear Page Report" : "Report Damaged Page", systemImage: "exclamationmark.triangle") }
            Button { showSettings = true } label: { Label("Reader Settings", systemImage: "textformat.size") }
            Toggle(isOn: $autoHideControls) { Label("Auto-Hide Controls", systemImage: "eye.slash") }
            Section { Label(bufferStatus, systemImage: "square.stack.3d.down.right").accessibilityIdentifier("MangaBufferStatus") }
        } label: { readerControlLabel("ellipsis") }
        .mangaReaderGlassControl()
        .accessibilityLabel("Reader Options")
    }

    private func readerControlLabel(_ systemName: String) -> some View {
        Image(systemName: systemName)
            .font(.subheadline.weight(.semibold))
            .frame(width: 48, height: 48)
            .contentShape(Circle())
            .glassEffect(.regular.interactive(), in: .circle)
    }

    private var settingsSheet: some View {
        NavigationStack {
            Form {
                Picker("Reading Direction", selection: $directionRaw) { ForEach(MangaReadingDirection.allCases) { Text($0.title).tag($0.rawValue) } }
                Picker("Reading Mode", selection: $modeRaw) { ForEach(MangaReadingMode.allCases) { Text($0.title).tag($0.rawValue) } }
                Picker("Page Fit", selection: $fitRaw) { ForEach(MangaFitMode.allCases) { Text($0.title).tag($0.rawValue) } }
                Picker("Appearance", selection: $appearanceRaw) { ForEach(MangaAppearance.allCases) { Text($0.title).tag($0.rawValue) } }
                Section("Display") {
                    Slider(value: $preferredBrightness, in: 0.1...1) { Text("Brightness") }
                        .onChange(of: preferredBrightness) { _, value in activeScreen?.brightness = CGFloat(value) }
                    Toggle("Keep Screen Awake", isOn: $keepAwake)
                        .onChange(of: keepAwake) { _, value in UIApplication.shared.isIdleTimerDisabled = value }
                    Toggle("Live Activity", isOn: $liveActivityEnabled)
                        .onChange(of: liveActivityEnabled) { _, value in
                            if value { publishLiveActivity() } else { MangaReadingActivityController.shared.disable() }
                        }
                }
            }
            .navigationTitle("Reader Settings").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { showSettings = false } } }
        }
    }

    private var progressText: String {
        guard let current else { return "Manga" }
        if let page = current.lastPage { return "\(current.entry.originalName) • \(page + 1) of \(current.entry.pageCount ?? 0)" }
        return current.entry.originalName
    }
    private var isCurrentBookmarked: Bool { guard let current, let page = current.lastPage else { return false }; return currentEntry?.bookmarkedPages?.contains(page) == true }
    private var currentIsReported: Bool { guard let current, let page = current.lastPage else { return false }; return currentEntry?.reportedPages?.contains(page) == true }

    private func setControlsVisible(_ visible: Bool) { withAnimation(.easeInOut(duration: 0.2)) { controlsVisible = visible }; if visible { scheduleAutoHide() } }
    private func scheduleAutoHide() { controlsGeneration += 1 }
    private func step(_ delta: Int) { let index = MangaReaderLogic.steppedIndex(current: logicalIndex, delta: delta, count: logicalPositions.count); withAnimation(.snappy) { selectedID = logicalPositions[index].id }; setControlsVisible(true) }
    /// Resolves the position id that displays `page` of `entry` in the current
    /// fit mode, using the same grouping the position arrays were built from.
    private func positionID(for entry: VaultEntry, page: Int) -> String? {
        let groups = MangaReaderLogic.pageGroups(pageCount: entry.pageCount ?? 0, spread: fit == .spread)
        guard let group = groups.first(where: { $0.contains(page) }) else { return nil }
        return "\(entry.id.uuidString)-pages-\(group.map(String.init).joined(separator: "-"))"
    }

    private func continueFromCover(_ position: MangaReaderPosition) {
        let saved = position.entry.lastPageIndex ?? 0
        if let target = positionID(for: position.entry, page: saved) {
            selectedID = target
        } else if let index = currentIndexByID[position.id], logicalPositions.indices.contains(index + 1) {
            selectedID = logicalPositions[index + 1].id
        }
    }
    private func selectChapter(_ entry: VaultEntry, page: Int?) {
        let target = page ?? entry.lastPageIndex ?? 0
        selectedID = positionID(for: entry, page: target)
        showChapters = false; showQuickJump = false; setControlsVisible(true)
    }
    private func positionChanged() {
        guard let current, let page = current.lastPage else { return }
        if timedEntryID != current.entry.id {
            saveUnsavedProgress()
            recordElapsedReadingTime()
            timedEntryID = current.entry.id
            sessionStarted = Date()
        }
        // Publishing the manifest invalidates the reader and every library
        // observer, so progress is held here and saved on chapter change,
        // backgrounding, or close rather than on every page turn.
        unsavedProgress = (current.entry.id, page)
        readingStateSaveTask?.cancel()
        readingStateSaveTask = Task {
            try? await Task.sleep(for: .milliseconds(1_250))
            guard !Task.isCancelled else { return }
            publishLiveActivity()
        }
        prefetchCurrentPosition()
        scheduleAutoHide()
    }
    private func saveUnsavedProgress() {
        guard let progress = unsavedProgress else { return }
        unsavedProgress = nil
        Task { await model.saveReadingState(entryID: progress.entryID, page: progress.page) }
    }
    private func prefetchCurrentPosition() {
        guard let current, let page = current.lastPage else { return }
        let maxPixelSize = pagePixelSize
        let budget = MangaReaderLogic.prefetchBudget(
            maxPixelSize: maxPixelSize,
            decodedCostLimit: VaultImageLoader.mangaDecodedCostLimit,
            constrained: MangaReaderLogic.isResourceConstrained
        )
        if bufferAnchorEntryID == current.entry.id,
           page >= bufferAnchorPage - budget.decodedBehind,
           page - bufferAnchorPage < max(2, budget.decodedAhead / 2) {
            return
        }
        let nextChapter = chapters.drop(while: { $0.id != current.entry.id }).dropFirst().first
        let shouldStageNextChapter = page >= max(0, (current.entry.pageCount ?? 0) - 10)
        prefetchTask?.cancel()
        bufferAnchorEntryID = current.entry.id
        bufferAnchorPage = page
        bufferedPageCount = 0
        isBuffering = true
        prefetchTask = Task(priority: .utility) {
            model.trimComicPages(for: current.entry, before: page - budget.retainedBehind)
            let ready = await model.prefetchComicPages(
                for: current.entry,
                around: page,
                maxPixelSize: maxPixelSize,
                ahead: budget.decodedAhead,
                behind: budget.decodedBehind
            )
            guard !Task.isCancelled,
                  bufferAnchorEntryID == current.entry.id,
                  bufferAnchorPage == page else { return }
            bufferedPageCount = ready
            isBuffering = false
            await model.prefetchComicPageFiles(for: current.entry, around: page, ahead: budget.extractedAhead)
            guard !Task.isCancelled else { return }
            if shouldStageNextChapter, let nextChapter {
                await model.prefetchComicPageFiles(for: nextChapter, around: -1)
            }
        }
    }
    private func closeReader() { dismiss() }
    private func publishLiveActivity() {
        guard liveActivityEnabled, let current, let page = current.lastPage else { return }
        let entry = current.entry
        let series = entry.bookSeries ?? request.entry.bookSeries ?? "Manga"
        let state = MangaReadingActivityAttributes.ContentState(
            entryID: entry.id,
            chapterTitle: entry.bookChapter.map { "Chapter \($0.formatted())" } ?? entry.bookTitle ?? entry.originalName,
            page: page,
            pageCount: entry.pageCount ?? 0
        )
        Task {
            let pageURL = await model.comicPageURL(for: entry, pageIndex: page)
            await MangaReadingActivityController.shared.show(series: series, state: state, pageURL: pageURL)
        }
    }
    private func recordElapsedReadingTime() {
        guard let entryID = timedEntryID else { return }
        let seconds = Date().timeIntervalSince(sessionStarted)
        timedEntryID = nil
        guard seconds > 0 else { return }
        Task { await model.addReadingDuration(entryID: entryID, seconds: seconds) }
    }
    private func toggleBookmark() { guard let current, let page = current.lastPage else { return }; Task { _ = await model.togglePageBookmark(entryID: current.entry.id, page: page) } }
    private func reportCurrentPage() { guard let current, let page = current.lastPage else { return }; Task { let reported = await model.toggleReportedPage(entryID: current.entry.id, page: page); model.statusMessage = reported ? "Page marked for review." : "Page report cleared." } }
    private func currentPageURL() async -> URL? { guard let current, let page = current.lastPage else { return nil }; return await model.comicPageURL(for: current.entry, pageIndex: page) }
    private func shareCurrentPage() { Task { if let url = await currentPageURL() { sharePage = MangaSharePage(url: url) } } }
    private func copyCurrentPage() { Task { if let url = await currentPageURL(), let image = UIImage(contentsOfFile: url.path) { UIPasteboard.general.image = image; model.statusMessage = "Page copied." } } }
    private func saveCurrentPage() {
        Task {
            guard let url = await currentPageURL(), let image = UIImage(contentsOfFile: url.path) else { return }
            let status = await withCheckedContinuation { continuation in PHPhotoLibrary.requestAuthorization(for: .addOnly) { continuation.resume(returning: $0) } }
            guard status == .authorized || status == .limited else { model.statusMessage = "Photos access was not granted."; return }
            do {
                try await Self.addToPhotoLibrary(image)
                model.statusMessage = "Page saved to Photos."
            } catch { model.errorMessage = error.localizedDescription }
        }
    }

    /// Photos runs the change block on its own transaction queue. Written
    /// inline in this `@MainActor` view the block would inherit main-actor
    /// isolation, and Swift 6 traps the moment Photos calls it off the main
    /// queue. Building it from a nonisolated context keeps it unisolated.
    private nonisolated static func addToPhotoLibrary(_ image: UIImage) async throws {
        try await PHPhotoLibrary.shared().performChanges {
            PHAssetChangeRequest.creationRequestForAsset(from: image)
        }
    }
}

private struct MangaReaderPositionView: View {
    let model: VaultViewModel
    let position: MangaReaderPosition
    let fit: MangaFitMode
    let vertical: Bool
    let maxPixelSize: Int
    let loadPriority: VaultThumbnailLoadPriority
    let continueReading: () -> Void
    var body: some View {
        if let pages = position.pages {
            HStack(spacing: fit == .spread ? 2 : 0) {
                ForEach(pages, id: \.self) { page in MangaNativePage(model: model, entry: position.entry, page: page, fit: fit, vertical: vertical, maxPixelSize: maxPixelSize, loadPriority: loadPriority) }
            }
        } else {
            MangaNativeCover(model: model, entry: position.entry, continueReading: continueReading)
        }
    }
}

private struct MangaNativePage: View {
    let model: VaultViewModel
    let entry: VaultEntry
    let page: Int
    let fit: MangaFitMode
    let vertical: Bool
    let maxPixelSize: Int
    let loadPriority: VaultThumbnailLoadPriority
    @State private var image: UIImage?
    @State private var pageAspectRatio: CGFloat = 0.70
    var body: some View {
        let shown = image ?? cachedImage
        Group {
            if vertical {
                ZStack { pageContent(shown) }
                    .frame(maxWidth: .infinity)
                    .aspectRatio(shown.map { $0.size.width / max(1, $0.size.height) } ?? pageAspectRatio, contentMode: .fit)
            } else {
                pageContent(shown).frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task(id: "\(entry.id)-\(page)", priority: loadPriority.taskPriority) {
            guard let url = await model.comicPageURL(for: entry, pageIndex: page, priority: loadPriority) else { return }
            guard !Task.isCancelled else { return }
            guard let loaded = await VaultImageLoader.mangaPageImage(at: url, maxPixelSize: maxPixelSize, priority: loadPriority.taskPriority),
                  !Task.isCancelled else { return }
            if vertical, loaded.size.height > 0 {
                pageAspectRatio = loaded.size.width / loaded.size.height
            }
            image = loaded
        }
        // Lazy stacks retain their child state. Drop the strong full-resolution
        // bitmap when a page leaves the viewport; the bounded decoded cache still
        // makes nearby backtracking instant without retaining every visited page.
        .onDisappear { image = nil }
    }

    private var cachedImage: UIImage? {
        model.cachedComicPageURL(for: entry, pageIndex: page)
            .flatMap { VaultImageLoader.cachedMangaPageImage(at: $0, maxPixelSize: maxPixelSize) }
    }

    @ViewBuilder private func pageContent(_ image: UIImage?) -> some View {
        if let image {
            if vertical { Image(uiImage: image).resizable().scaledToFit() }
            else { MangaZoomImage(image: image, fit: fit) }
        } else {
            VStack(spacing: 10) {
                ProgressView().tint(.white)
                Text("Loading page \(page + 1)…")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
    }
}

private struct MangaNativeCover: View {
    let model: VaultViewModel
    let entry: VaultEntry
    let continueReading: () -> Void
    @State private var cover: UIImage?
    var body: some View {
        VStack(spacing: 14) {
            Spacer()
            if let cover { Image(uiImage: cover).resizable().scaledToFit().frame(maxHeight: 520).clipShape(RoundedRectangle(cornerRadius: 14)) }
            else { ProgressView().tint(.white) }
            Text(entry.bookTitle ?? entry.originalName).font(.title2.bold()).multilineTextAlignment(.center)
            Text("\((entry.lastPageIndex.map { $0 + 1 }) ?? 0) of \(entry.pageCount ?? 0) pages read").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            Button(entry.lastPageIndex == nil ? "Start Chapter" : "Continue Reading", action: continueReading).buttonStyle(.borderedProminent)
            Spacer()
        }
        .padding(24)
        .task { guard let url = await model.thumbnailURL(for: entry) else { return }; cover = UIImage(contentsOfFile: url.path) }
    }
}

private struct MangaPageThumbnail: View {
    let model: VaultViewModel
    let entry: VaultEntry
    let page: Int
    @State private var image: UIImage?
    var body: some View {
        Group { if let image { Image(uiImage: image).resizable().scaledToFit() } else { ProgressView() } }
            .task(id: "\(entry.id)-\(page)") {
                try? await Task.sleep(for: .milliseconds(60))
                guard !Task.isCancelled,
                      let url = await model.comicPageURL(for: entry, pageIndex: page, priority: .visible),
                      !Task.isCancelled,
                      let loaded = await VaultImageLoader.mangaPageImage(at: url, maxPixelSize: 512, priority: .userInitiated),
                      !Task.isCancelled else { return }
                image = loaded
            }
    }
}

private struct MangaQuickJumpSheet: View {
    @ObservedObject var model: VaultViewModel
    let chapters: [VaultEntry]
    let currentEntryID: UUID?
    let currentPage: Int?
    let rightToLeft: Bool
    let select: (VaultEntry, Int?) -> Void
    let showAllChapters: () -> Void
    @State private var browsedID: UUID?

    private var browsed: VaultEntry? {
        let id = browsedID ?? currentEntryID
        return chapters.first { $0.id == id }
    }
    private var browsedIndex: Int? { browsed.flatMap { entry in chapters.firstIndex { $0.id == entry.id } } }

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 16) {
                chapterStrip
                pageStrip
                Spacer(minLength: 0)
            }
            .padding(.top, 8)
            .navigationTitle(browsed.map(chapterTitle) ?? "Chapters")
            .navigationSubtitle(subtitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItemGroup(placement: .topBarLeading) {
                    Button { moveChapter(-1) } label: { Label("Previous Chapter", systemImage: "chevron.left") }
                        .disabled((browsedIndex ?? 0) == 0)
                    Button { moveChapter(1) } label: { Label("Next Chapter", systemImage: "chevron.right") }
                        .disabled((browsedIndex ?? chapters.count) + 1 >= chapters.count)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button { showAllChapters() } label: { Label("All Chapters", systemImage: "list.bullet") }
                }
            }
        }
        .sensoryFeedback(.selection, trigger: browsedID)
    }

    private var subtitle: String {
        guard let browsed else { return "" }
        let total = browsed.pageCount ?? 0
        if browsed.id == currentEntryID, let currentPage { return "Page \(currentPage + 1) of \(total)" }
        let read = browsed.lastPageIndex.map { $0 + 1 } ?? 0
        return read > 0 ? "\(read) of \(total) read" : "\(total) pages"
    }

    private var chapterStrip: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal) {
                LazyHStack(spacing: 8) {
                    ForEach(chapters) { chapter in
                        let isBrowsed = chapter.id == browsed?.id
                        Button { withAnimation(.snappy) { browsedID = chapter.id } } label: {
                            HStack(spacing: 5) {
                                if chapter.id == currentEntryID { Image(systemName: "book.fill").font(.caption2) }
                                Text(chapterChipTitle(chapter)).font(.subheadline.weight(.medium).monospacedDigit())
                            }
                            .padding(.horizontal, 14).frame(height: 36)
                            .foregroundStyle(isBrowsed ? Color.white : Color.primary)
                            .background(isBrowsed ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.fill.tertiary), in: .capsule)
                            .overlay(alignment: .bottom) {
                                if isRead(chapter), !isBrowsed { Capsule().fill(.green).frame(width: 14, height: 3).offset(y: -3) }
                            }
                        }
                        .buttonStyle(.plain)
                        .id(chapter.id)
                    }
                }
                .scrollTargetLayout()
                .padding(.horizontal, 16)
            }
            .scrollIndicators(.hidden)
            .frame(height: 40)
            .onAppear { if let currentEntryID { proxy.scrollTo(currentEntryID, anchor: .center) } }
            .onChange(of: browsedID) { _, id in if let id { withAnimation(.snappy) { proxy.scrollTo(id, anchor: .center) } } }
        }
    }

    @ViewBuilder private var pageStrip: some View {
        if let browsed {
            let pageCount = browsed.pageCount ?? 0
            let highlighted = browsed.id == currentEntryID ? currentPage : browsed.lastPageIndex
            ScrollViewReader { proxy in
                ScrollView(.horizontal) {
                    LazyHStack(spacing: 10) {
                        ForEach(0..<pageCount, id: \.self) { page in
                            Button { select(browsed, page) } label: {
                                VStack(spacing: 6) {
                                    MangaPageThumbnail(model: model, entry: browsed, page: page)
                                        .frame(width: 96, height: 138)
                                        .background(.fill.quaternary)
                                        .clipShape(.rect(cornerRadius: 10))
                                        .overlay {
                                            RoundedRectangle(cornerRadius: 10)
                                                .strokeBorder(page == highlighted ? Color.accentColor : .clear, lineWidth: 3)
                                        }
                                    Text("\(page + 1)")
                                        .font(.caption.monospacedDigit().weight(page == highlighted ? .bold : .regular))
                                        .foregroundStyle(page == highlighted ? Color.accentColor : .secondary)
                                }
                                .environment(\.layoutDirection, .leftToRight)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Page \(page + 1)")
                            .id(page)
                        }
                    }
                    .scrollTargetLayout()
                    .padding(.horizontal, 16)
                }
                .scrollIndicators(.hidden)
                .scrollTargetBehavior(.viewAligned)
                .environment(\.layoutDirection, rightToLeft ? .rightToLeft : .leftToRight)
                .frame(height: 170)
                .onAppear { if let highlighted { proxy.scrollTo(highlighted, anchor: .center) } }
                .onChange(of: browsed.id) { _, _ in proxy.scrollTo(highlighted ?? 0, anchor: .center) }
            }
        }
    }

    private func moveChapter(_ delta: Int) {
        guard let index = browsedIndex, chapters.indices.contains(index + delta) else { return }
        withAnimation(.snappy) { browsedID = chapters[index + delta].id }
    }
    private func isRead(_ chapter: VaultEntry) -> Bool {
        guard let last = chapter.lastPageIndex, let total = chapter.pageCount, total > 0 else { return false }
        return last + 1 >= total
    }
    private func chapterChipTitle(_ chapter: VaultEntry) -> String {
        if let number = chapter.bookChapter { return "Ch. \(number.formatted())" }
        if let volume = chapter.bookVolume { return "Vol. \(volume.formatted())" }
        return chapter.bookTitle ?? chapter.originalName
    }
    private func chapterTitle(_ chapter: VaultEntry) -> String {
        chapter.bookChapter.map { "Chapter \($0.formatted())" } ?? chapter.bookTitle ?? chapter.originalName
    }
}

private struct MangaChapterNavigator: View {
    private struct Bookmark: Identifiable {
        let chapter: VaultEntry
        let page: Int
        var id: String { "\(chapter.id.uuidString)-\(page)" }
    }
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var model: VaultViewModel
    let chapters: [VaultEntry]
    let select: (VaultEntry, Int?) -> Void
    @State private var selection = Set<UUID>()
    @State private var editMode: EditMode = .inactive
    var body: some View {
        NavigationStack {
            List(selection: $selection) {
                let bookmarked = chapters.flatMap { chapter in
                    (chapter.bookmarkedPages ?? []).map { Bookmark(chapter: chapter, page: $0) }
                }
                if !bookmarked.isEmpty {
                    Section("Bookmarks") {
                        ForEach(bookmarked) { bookmark in
                            Button { select(bookmark.chapter, bookmark.page) } label: {
                                Label("\(bookmark.chapter.originalName) • Page \(bookmark.page + 1)", systemImage: "bookmark.fill")
                            }
                        }
                    }
                }
                Section("Chapters") {
                ForEach(chapters) { chapter in
                    HStack(spacing: 12) {
                        MangaChapterCoverThumbnail(model: model, entry: chapter).frame(width: 50, height: 68).clipShape(RoundedRectangle(cornerRadius: 8))
                        VStack(alignment: .leading, spacing: 5) {
                            Text(chapter.bookTitle ?? chapter.originalName).foregroundStyle(.primary)
                            let read = (chapter.lastPageIndex.map { $0 + 1 }) ?? 0
                            Text("\(read) of \(chapter.pageCount ?? 0)").font(.caption).foregroundStyle(.secondary)
                            ProgressView(value: Double(read), total: Double(max(1, chapter.pageCount ?? 1)))
                            if let lastRead = chapter.lastReadAt {
                                Text("Last read \(lastRead, style: .relative) • \(formattedDuration(chapter.readingSeconds ?? 0))")
                                    .font(.caption2).foregroundStyle(.tertiary)
                            }
                        }
                        Spacer()
                        Menu {
                            Button { markReadThrough(chapter) } label: {
                                Label("Mark This Chapter and All Previous Chapters Read", systemImage: "checkmark.circle.fill")
                            }
                            Button { Task { await model.setComicReadState(entryIDs: [chapter.id], read: false) } } label: {
                                Label("Mark Chapter Unread", systemImage: "circle")
                            }
                        } label: {
                            Image(systemName: "ellipsis.circle")
                                .font(.title3)
                                .frame(width: 44, height: 44)
                                .contentShape(Rectangle())
                        }
                        .accessibilityLabel("Chapter Reading Actions")
                    }
                    .contentShape(Rectangle())
                    .onTapGesture {
                        if editMode.isEditing {
                            if selection.contains(chapter.id) { selection.remove(chapter.id) }
                            else { selection.insert(chapter.id) }
                        } else {
                            select(chapter, nil)
                        }
                    }
                    .tag(chapter.id)
                .contextMenu {
                    Button { markReadThrough(chapter) } label: {
                        Label("Mark This Chapter and All Previous Chapters Read", systemImage: "checkmark.circle.fill")
                    }
                    Button { Task { await model.setComicReadState(entryIDs: [chapter.id], read: false) } } label: {
                        Label("Mark Chapter Unread", systemImage: "circle")
                    }
                }
                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                    Button { markReadThrough(chapter) } label: { Label("Read Through", systemImage: "checkmark.circle.fill") }
                        .tint(.green)
                }
                }
                }
            }
            .environment(\.editMode, $editMode)
            .navigationTitle("Chapters").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } }
                ToolbarItemGroup(placement: .primaryAction) {
                    if editMode.isEditing {
                        Menu {
                            Button("Mark Selected Read", systemImage: "checkmark.circle") { setSelected(read: true) }
                            Button("Mark Selected Unread", systemImage: "circle") { setSelected(read: false) }
                            Divider()
                            Button("Mark All Read", systemImage: "checkmark.circle.fill") { setAll(read: true) }
                            Button("Mark All Unread", systemImage: "circle.dashed") { setAll(read: false) }
                        } label: { Label("Reading Status", systemImage: "ellipsis.circle") }
                    }
                    Button(editMode.isEditing ? "Done" : "Select") {
                        withAnimation { editMode = editMode.isEditing ? .inactive : .active }
                        if !editMode.isEditing { selection.removeAll() }
                    }
                }
            }
        }
    }
    private func setSelected(read: Bool) {
        let ids = selection
        guard !ids.isEmpty else { return }
        Task { await model.setComicReadState(entryIDs: ids, read: read) }
        selection.removeAll()
        editMode = .inactive
    }
    private func setAll(read: Bool) {
        Task { await model.setComicReadState(entryIDs: Set(chapters.map(\.id)), read: read) }
        selection.removeAll()
        editMode = .inactive
    }
    private func markReadThrough(_ chapter: VaultEntry) {
        guard let index = chapters.firstIndex(where: { $0.id == chapter.id }) else { return }
        let ids = Set(chapters.prefix(index + 1).map(\.id))
        Task { await model.setComicReadState(entryIDs: ids, read: true) }
    }
    private func formattedDuration(_ seconds: Double) -> String {
        let minutes = Int(seconds) / 60
        return minutes < 1 ? "<1 min" : "\(minutes) min"
    }
}

private extension View {
    func mangaReaderGlassControl() -> some View {
        buttonStyle(.plain)
            .frame(width: 48, height: 48)
            .contentShape(Circle())
            .vaultPressFeedback()
    }
}

private struct MangaChapterCoverThumbnail: View {
    let model: VaultViewModel
    let entry: VaultEntry
    @State private var image: UIImage?
    var body: some View { Group { if let image { Image(uiImage: image).resizable().scaledToFill() } else { Color.secondary.opacity(0.2) } }.task { guard let url = await model.thumbnailURL(for: entry) else { return }; image = UIImage(contentsOfFile: url.path) } }
}

private struct MangaZoomRequest: Equatable {
    let id = UUID()
    let location: CGPoint
}

extension EnvironmentValues {
    @Entry fileprivate var mangaZoomRequest: MangaZoomRequest?
}

private struct MangaZoomImage: UIViewRepresentable {
    let image: UIImage
    let fit: MangaFitMode
    @Environment(\.mangaZoomRequest) private var zoomRequest
    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeUIView(context: Context) -> UIScrollView {
        context.coordinator.handledZoomRequestID = zoomRequest?.id
        let scroll = UIScrollView(); scroll.delegate = context.coordinator; scroll.minimumZoomScale = 1; scroll.maximumZoomScale = 6; scroll.bouncesZoom = true
        // At 1x the outer paging scroll view must own horizontal pans. The page
        // only starts panning after a pinch zoom, avoiding nested-scroll gesture
        // arbitration on every frame of a normal page swipe.
        scroll.panGestureRecognizer.isEnabled = false
        scroll.isDirectionalLockEnabled = true
        scroll.decelerationRate = .fast
        let view = context.coordinator.imageView; view.translatesAutoresizingMaskIntoConstraints = false; scroll.addSubview(view)
        NSLayoutConstraint.activate([view.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor), view.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor), view.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor), view.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor), view.widthAnchor.constraint(equalTo: scroll.frameLayoutGuide.widthAnchor), view.heightAnchor.constraint(equalTo: scroll.frameLayoutGuide.heightAnchor)])
        return scroll
    }
    func updateUIView(_ scroll: UIScrollView, context: Context) {
        if context.coordinator.imageView.image !== image {
            context.coordinator.imageView.image = image
        }
        context.coordinator.imageView.contentMode = fit == .width ? .scaleAspectFill : (fit == .original ? .center : .scaleAspectFit)
        if let zoomRequest, zoomRequest.id != context.coordinator.handledZoomRequestID {
            context.coordinator.handledZoomRequestID = zoomRequest.id
            context.coordinator.toggleZoom(in: scroll, at: zoomRequest.location)
        }
    }
    final class Coordinator: NSObject, UIScrollViewDelegate {
        let imageView = UIImageView()
        var handledZoomRequestID: UUID?
        func toggleZoom(in scroll: UIScrollView, at windowLocation: CGPoint) {
            guard scroll.window != nil, scroll.bounds.contains(scroll.convert(windowLocation, from: nil)) else { return }
            if scroll.zoomScale > scroll.minimumZoomScale + 0.01 {
                scroll.setZoomScale(scroll.minimumZoomScale, animated: true)
                return
            }
            let point = imageView.convert(windowLocation, from: nil)
            let scale = min(scroll.maximumZoomScale, 2.5)
            let size = CGSize(width: scroll.bounds.width / scale, height: scroll.bounds.height / scale)
            scroll.zoom(to: CGRect(x: point.x - size.width / 2, y: point.y - size.height / 2, width: size.width, height: size.height), animated: true)
        }
        func viewForZooming(in scrollView: UIScrollView) -> UIView? { imageView }
        func scrollViewDidZoom(_ scrollView: UIScrollView) {
            scrollView.panGestureRecognizer.isEnabled = scrollView.zoomScale > scrollView.minimumZoomScale + 0.01
        }
    }
}

private struct MangaSharePage: Identifiable { let id = UUID(); let url: URL }
private struct MangaPageActivitySheet: UIViewControllerRepresentable {
    let url: URL
    func makeUIViewController(context: Context) -> UIActivityViewController { UIActivityViewController(activityItems: [url], applicationActivities: nil) }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
