import AVKit
import PDFKit
import SwiftUI
import WebKit

struct ReaderRequest: Identifiable {
    let id = UUID()
    let entry: VaultEntry
    let url: URL
}

struct PDFReaderView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var model: VaultViewModel
    let request: ReaderRequest
    @StateObject private var session: PDFReaderSession

    init(model: VaultViewModel, request: ReaderRequest) {
        self.model = model
        self.request = request
        _session = StateObject(wrappedValue: PDFReaderSession(url: request.url, initialPage: request.entry.lastPageIndex ?? 0))
    }

    var body: some View {
        NavigationStack {
            PDFKitPageView(session: session)
                .ignoresSafeArea(edges: .bottom)
                .navigationTitle(request.entry.originalName)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) {
                        Button { close() } label: { Image(systemName: "chevron.down") }
                            .accessibilityLabel("Close Reader")
                    }
                    ToolbarItemGroup(placement: .bottomBar) {
                        Button { session.goBack() } label: { Image(systemName: "chevron.left") }
                            .disabled(session.pageIndex == 0)
                        Spacer()
                        Text("\(session.pageIndex + 1) of \(max(session.pageCount, 1))")
                            .font(.caption.monospacedDigit())
                        Spacer()
                        Button { session.highlightSelection() } label: { Image(systemName: "highlighter") }
                            .disabled(!session.hasSelection)
                        Button { session.goForward() } label: { Image(systemName: "chevron.right") }
                            .disabled(session.pageIndex + 1 >= session.pageCount)
                    }
                }
        }
        .interactiveDismissDisabled()
    }

    private func close() {
        let page = session.pageIndex
        let data = session.hasDocumentChanges ? session.document?.dataRepresentation() : nil
        dismiss()
        Task {
            if let data { await model.saveEditedPDF(entry: request.entry, data: data, page: page, pageCount: session.pageCount) }
            else { await model.saveReadingState(entryID: request.entry.id, page: page, pageCount: session.pageCount) }
        }
    }
}

@MainActor
final class PDFReaderSession: ObservableObject {
    let document: PDFDocument?
    @Published var pageIndex: Int
    @Published var pageCount: Int
    @Published var hasSelection = false
    @Published private(set) var hasDocumentChanges = false
    weak var pdfView: PDFView?

    init(url: URL, initialPage: Int) {
        document = PDFDocument(url: url)
        pageCount = document?.pageCount ?? 0
        pageIndex = min(max(0, initialPage), max(0, (document?.pageCount ?? 1) - 1))
    }

    func attach(_ view: PDFView) {
        pdfView = view
        view.document = document
        view.displayMode = .singlePage
        view.displayDirection = .horizontal
        view.displaysPageBreaks = true
        view.autoScales = true
        view.usePageViewController(true, withViewOptions: [UIPageViewController.OptionsKey.interPageSpacing: 12])
        if let page = document?.page(at: pageIndex) { view.go(to: page) }
        NotificationCenter.default.addObserver(forName: .PDFViewPageChanged, object: view, queue: .main) { [weak self, weak view] _ in
            Task { @MainActor in
                guard let self, let view, let page = view.currentPage else { return }
                self.pageIndex = self.document?.index(for: page) ?? 0
            }
        }
        NotificationCenter.default.addObserver(forName: .PDFViewSelectionChanged, object: view, queue: .main) { [weak self, weak view] _ in
            Task { @MainActor in self?.hasSelection = view?.currentSelection?.string?.isEmpty == false }
        }
    }

    func goBack() { if let page = document?.page(at: max(0, pageIndex - 1)) { pdfView?.go(to: page) } }
    func goForward() { if let page = document?.page(at: min(pageCount - 1, pageIndex + 1)) { pdfView?.go(to: page) } }

    func highlightSelection() {
        guard let selection = pdfView?.currentSelection else { return }
        for line in selection.selectionsByLine() {
            for page in line.pages {
                let bounds = line.bounds(for: page)
                let annotation = PDFAnnotation(bounds: bounds, forType: .highlight, withProperties: nil)
                annotation.color = .systemYellow.withAlphaComponent(0.45)
                page.addAnnotation(annotation)
            }
        }
        pdfView?.clearSelection()
        hasSelection = false
        hasDocumentChanges = true
    }
}

private struct PDFKitPageView: UIViewRepresentable {
    @ObservedObject var session: PDFReaderSession
    func makeUIView(context: Context) -> PDFView {
        let view = PDFView(); session.attach(view); return view
    }
    func updateUIView(_ uiView: PDFView, context: Context) {}
}

private struct LegacyComicReaderView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var model: VaultViewModel
    let request: ReaderRequest
    @State private var selectedPositionID: String?
    @State private var orderedPositionIDs: [String] = []
    @State private var positionsByID: [String: ComicReadingPosition] = [:]

    init(model: VaultViewModel, request: ReaderRequest) {
        self.model = model
        self.request = request
        _selectedPositionID = State(initialValue: "\(request.entry.id.uuidString)-cover")
        // The reading order is built once per presentation. Recomputing it in
        // the body re-filtered the manifest and re-expanded one position per
        // page of every chapter — tens of thousands of structs — several
        // times per render, and an O(n) lookup per page turn on top.
        let chapters = model.manifest.entries
            .filter { $0.folderID == request.entry.folderID && $0.deletedAt == nil && $0.kind == .comic }
            .sorted {
                let lhs = $0.bookChapter ?? $0.bookVolume ?? .greatestFiniteMagnitude
                let rhs = $1.bookChapter ?? $1.bookVolume ?? .greatestFiniteMagnitude
                return lhs == rhs ? $0.originalName.localizedStandardCompare($1.originalName) == .orderedAscending : lhs < rhs
            }
        var positionsByID: [String: ComicReadingPosition] = [:]
        var orderedIDs: [String] = []
        positionsByID.reserveCapacity(chapters.reduce(0) { $0 + 1 + ($1.pageCount ?? 0) })
        orderedIDs.reserveCapacity(positionsByID.capacity)
        for chapter in chapters {
            let cover = ComicReadingPosition(entry: chapter, pageIndex: nil)
            positionsByID[cover.id] = cover
            orderedIDs.append(cover.id)
            for page in 0..<(chapter.pageCount ?? 0) {
                let position = ComicReadingPosition(entry: chapter, pageIndex: page)
                positionsByID[position.id] = position
                orderedIDs.append(position.id)
            }
        }
        _positionsByID = State(initialValue: positionsByID)
        _orderedPositionIDs = State(initialValue: orderedIDs)
    }

    var body: some View {
        NavigationStack {
            ScrollView(.horizontal) {
                LazyHStack(spacing: 0) {
                    ForEach(orderedPositionIDs, id: \.self) { id in
                        if let position = positionsByID[id] {
                            Group {
                                if let page = position.pageIndex {
                                    DynamicComicPage(model: model, entry: position.entry, pageIndex: page)
                                } else {
                                    ComicChapterCover(model: model, entry: position.entry) {
                                        let target = min(position.entry.lastPageIndex ?? 0, max(0, (position.entry.pageCount ?? 1) - 1))
                                        withAnimation(.snappy) { selectedPositionID = "\(position.entry.id.uuidString)-page-\(target)" }
                                    }
                                }
                            }
                            .containerRelativeFrame(.horizontal)
                            .id(id)
                        }
                    }
                }
                .scrollTargetLayout()
            }
            .scrollIndicators(.hidden)
            .scrollTargetBehavior(.paging)
            .scrollPosition(id: $selectedPositionID)
            .scrollBounceBehavior(.basedOnSize)
            .background(Color.black.ignoresSafeArea())
            .navigationTitle(currentPosition?.entry.bookSeries ?? request.entry.bookSeries ?? "Manga")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button { dismiss() } label: { Image(systemName: "chevron.down") }
                }
                ToolbarItem(placement: .bottomBar) {
                    if let position = currentPosition {
                        Text(position.pageIndex.map { "\(position.entry.originalName) • \($0 + 1) of \(position.entry.pageCount ?? 0)" } ?? position.entry.originalName)
                            .font(.caption.monospacedDigit())
                    }
                }
            }
            .toolbarColorScheme(.dark, for: .navigationBar)
            .toolbarColorScheme(.dark, for: .bottomBar)
        }
        .preferredColorScheme(.dark)
        .onChange(of: selectedPositionID) { _, id in
            guard let id, let position = positionsByID[id], let page = position.pageIndex else { return }
            Task { await model.saveReadingState(entryID: position.entry.id, page: page) }
        }
        .interactiveDismissDisabled()
    }

    private var currentPosition: ComicReadingPosition? {
        selectedPositionID.flatMap { positionsByID[$0] }
    }
}

private struct ComicReadingPosition: Identifiable, Hashable {
    let entry: VaultEntry
    let pageIndex: Int?
    var id: String { pageIndex.map { "\(entry.id.uuidString)-page-\($0)" } ?? "\(entry.id.uuidString)-cover" }
}

private struct ComicChapterCover: View {
    @ObservedObject var model: VaultViewModel
    let entry: VaultEntry
    let continueReading: () -> Void
    @State private var cover: UIImage?

    var body: some View {
        VStack(spacing: 18) {
            Spacer()
            Group {
                if let cover { Image(uiImage: cover).resizable().scaledToFit() }
                else { ProgressView().tint(.white) }
            }
            .frame(maxHeight: 480)
            .clipShape(RoundedRectangle(cornerRadius: 16))
            VStack(spacing: 6) {
                Text(entry.bookTitle ?? entry.originalName).font(.title2.bold()).multilineTextAlignment(.center)
                Text(entry.bookSeries ?? "Manga").font(.headline).foregroundStyle(.secondary)
                if let author = entry.bookAuthor { Text(author).font(.subheadline).foregroundStyle(.secondary) }
                Text("\((entry.lastPageIndex.map { $0 + 1 }) ?? 0) of \(entry.pageCount ?? 0) pages read")
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                if let summary = entry.bookSummary { Text(summary).font(.caption).lineLimit(3).multilineTextAlignment(.center).foregroundStyle(.secondary) }
            }
            Button(entry.lastPageIndex == nil ? "Start Chapter" : "Continue Reading", action: continueReading)
                .buttonStyle(.borderedProminent)
            Spacer()
        }
        .padding(24)
        .foregroundStyle(.white)
        .task { guard let url = await model.thumbnailURL(for: entry) else { return }; cover = UIImage(contentsOfFile: url.path) }
    }
}

private struct DynamicComicPage: View {
    @ObservedObject var model: VaultViewModel
    let entry: VaultEntry
    let pageIndex: Int
    @State private var image: UIImage?

    var body: some View {
        Group { if let image { ZoomableReaderImage(image: image) } else { ProgressView().tint(.white) } }
            .task(id: "\(entry.id)-\(pageIndex)") {
                guard let url = await model.comicPageURL(for: entry, pageIndex: pageIndex) else { return }
                image = await Task.detached(priority: .userInitiated) {
                    VaultImageLoader.downsampledImage(at: url)
                }.value
            }
    }
}

private struct ComicPage: View {
    let archiveURL: URL
    let path: String
    @State private var image: UIImage?
    var body: some View {
        Group {
            if let image { ZoomableReaderImage(image: image) }
            else { ProgressView().tint(.white) }
        }
        .task(id: path) {
            guard let data = try? await Task.detached(operation: { try BookArchiveService.extractComicPage(at: path, from: archiveURL) }).value else { return }
            image = UIImage(data: data)
        }
    }
}

private struct ZoomableReaderImage: UIViewRepresentable {
    let image: UIImage
    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeUIView(context: Context) -> UIScrollView {
        let scroll = UIScrollView(); scroll.delegate = context.coordinator; scroll.minimumZoomScale = 1; scroll.maximumZoomScale = 5; scroll.bouncesZoom = true
        let imageView = context.coordinator.imageView; imageView.contentMode = .scaleAspectFit; imageView.translatesAutoresizingMaskIntoConstraints = false; scroll.addSubview(imageView)
        NSLayoutConstraint.activate([
            imageView.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor), imageView.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor),
            imageView.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor), imageView.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor),
            imageView.widthAnchor.constraint(equalTo: scroll.frameLayoutGuide.widthAnchor), imageView.heightAnchor.constraint(equalTo: scroll.frameLayoutGuide.heightAnchor)
        ])
        return scroll
    }
    func updateUIView(_ uiView: UIScrollView, context: Context) { context.coordinator.imageView.image = image }
    final class Coordinator: NSObject, UIScrollViewDelegate { let imageView = UIImageView(); func viewForZooming(in scrollView: UIScrollView) -> UIView? { imageView } }
}

struct EPUBReaderView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var model: VaultViewModel
    let request: ReaderRequest
    @StateObject private var session: EPUBReaderSession

    init(model: VaultViewModel, request: ReaderRequest) {
        self.model = model
        self.request = request
        _session = StateObject(wrappedValue: EPUBReaderSession(entry: request.entry))
    }

    var body: some View {
        NavigationStack {
            Group {
                if session.book == nil { ProgressView() }
                else { EPUBPagedWebView(session: session) }
            }
            .navigationTitle(session.book?.title ?? request.entry.originalName)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button { close() } label: { Image(systemName: "chevron.down") }
                }
                ToolbarItemGroup(placement: .bottomBar) {
                    Button { session.previousChapter() } label: { Image(systemName: "chevron.left") }
                        .disabled(session.chapterIndex == 0)
                    Spacer()
                    Text("Chapter \(session.chapterIndex + 1) • Page \(session.pageIndex + 1)")
                        .font(.caption.monospacedDigit())
                    Spacer()
                    Button { session.highlightSelection() } label: { Image(systemName: "highlighter") }
                    Button { session.nextChapter() } label: { Image(systemName: "chevron.right") }
                        .disabled(session.chapterIndex + 1 >= (session.book?.chapters.count ?? 0))
                }
            }
        }
        .task { await session.prepare(url: request.url, id: request.entry.id) }
        .interactiveDismissDisabled()
    }

    private func close() {
        let chapter = session.chapterIndex, page = session.pageIndex, highlights = session.highlights
        dismiss()
        Task { await model.saveReadingState(entryID: request.entry.id, page: page, chapter: chapter, highlights: highlights) }
    }
}

@MainActor
final class EPUBReaderSession: ObservableObject {
    @Published var book: BookArchiveService.EPUBBook?
    @Published var chapterIndex: Int
    @Published var pageIndex: Int
    @Published var highlights: [ReaderHighlight]
    weak var webView: WKWebView?

    init(entry: VaultEntry) {
        chapterIndex = entry.lastChapterIndex ?? 0
        pageIndex = entry.lastPageIndex ?? 0
        highlights = entry.readerHighlights ?? []
    }

    func prepare(url: URL, id: UUID) async {
        do {
            let parsed = try await Task.detached(priority: .userInitiated) { try BookArchiveService.prepareEPUB(at: url, identifier: id) }.value
            book = parsed
            chapterIndex = min(chapterIndex, max(0, parsed.chapters.count - 1))
        } catch { book = nil }
    }

    func previousChapter() { guard chapterIndex > 0 else { return }; chapterIndex -= 1; pageIndex = 0 }
    func nextChapter() { guard chapterIndex + 1 < (book?.chapters.count ?? 0) else { return }; chapterIndex += 1; pageIndex = 0 }
    func highlightSelection() { webView?.evaluateJavaScript("vaultHighlightSelection()") }
}

private struct EPUBPagedWebView: UIViewRepresentable {
    @ObservedObject var session: EPUBReaderSession

    func makeCoordinator() -> Coordinator { Coordinator(session: session) }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.userContentController.add(context.coordinator, name: "readerPage")
        config.userContentController.add(context.coordinator, name: "readerHighlight")
        let view = WKWebView(frame: .zero, configuration: config)
        view.navigationDelegate = context.coordinator
        view.scrollView.isPagingEnabled = true
        view.scrollView.alwaysBounceHorizontal = true
        view.scrollView.showsHorizontalScrollIndicator = false
        view.scrollView.contentInsetAdjustmentBehavior = .never
        session.webView = view
        context.coordinator.loadCurrent(in: view)
        return view
    }

    func updateUIView(_ webView: WKWebView, context: Context) {
        context.coordinator.session = session
        context.coordinator.loadCurrent(in: webView)
    }

    final class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
        var session: EPUBReaderSession
        private var loadedChapter = -1
        init(session: EPUBReaderSession) { self.session = session }

        func loadCurrent(in webView: WKWebView) {
            guard let book = session.book, book.chapters.indices.contains(session.chapterIndex), loadedChapter != session.chapterIndex else { return }
            loadedChapter = session.chapterIndex
            webView.loadFileURL(book.chapters[session.chapterIndex], allowingReadAccessTo: book.rootDirectory)
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            let texts = session.highlights.filter { $0.chapterIndex == session.chapterIndex }.map(\.text)
            let json = (try? JSONSerialization.data(withJSONObject: texts)).flatMap { String(data: $0, encoding: .utf8) } ?? "[]"
            let script = """
            (() => {
              const style = document.createElement('style');
              style.textContent = `html,body{height:100%;margin:0;overflow:hidden;background:#fff;color:#111} body{box-sizing:border-box;padding:24px 22px 48px;font:18px -apple-system-body;line-height:1.55;column-width:calc(100vw - 44px);column-gap:44px} img{max-width:100%;max-height:85vh;object-fit:contain} mark[data-vault]{background:#ffe46b}`;
              document.head.appendChild(style);
              const saved = \(json);
              function markText(text) { const walker=document.createTreeWalker(document.body,NodeFilter.SHOW_TEXT); let n; while(n=walker.nextNode()){ const i=n.nodeValue.indexOf(text); if(i>=0){ const r=document.createRange(); r.setStart(n,i); r.setEnd(n,i+text.length); const m=document.createElement('mark'); m.dataset.vault='1'; r.surroundContents(m); return; } } }
              saved.forEach(markText);
              window.vaultHighlightSelection=() => { const s=getSelection(); const text=s.toString().trim(); if(!text)return; const r=s.getRangeAt(0); const m=document.createElement('mark'); m.dataset.vault='1'; try{r.surroundContents(m)}catch(e){} s.removeAllRanges(); window.webkit.messageHandlers.readerHighlight.postMessage(text); };
              let timer; window.addEventListener('scroll',()=>{clearTimeout(timer);timer=setTimeout(()=>window.webkit.messageHandlers.readerPage.postMessage(Math.round(window.scrollX/window.innerWidth)),100)});
              requestAnimationFrame(()=>window.scrollTo(\(session.pageIndex)*window.innerWidth,0));
            })();
            """
            webView.evaluateJavaScript(script)
        }

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            if message.name == "readerPage", let page = message.body as? Int { Task { @MainActor in session.pageIndex = max(0, page) } }
            if message.name == "readerHighlight", let text = message.body as? String { Task { @MainActor in session.highlights.append(ReaderHighlight(chapterIndex: session.chapterIndex, text: text)) } }
        }
    }
}
