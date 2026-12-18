import SwiftUI
import WebKit

struct WebPageArchiveRequest: Identifiable {
    let id = UUID()
    let entry: VaultEntry
    let page: LoadedWebPage
}

/// Offline reader for whole-page archives: the extracted article text, hero
/// image, and source metadata captured at save time.
struct WebPageArchiveReaderView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @ObservedObject var model: VaultViewModel
    let request: WebPageArchiveRequest

    @State private var heroImage: UIImage?
    @State private var scrollID: Int?
    @State private var positionSave: Task<Void, Never>?
    @AppStorage("archive.reader.font") private var fontRaw = ArchiveReaderFont.serif.rawValue
    @AppStorage("archive.reader.size") private var sizeRaw = ArchiveReaderSize.standard.rawValue
    @AppStorage("archive.reader.spacing") private var spacingRaw = ArchiveReaderSpacing.standard.rawValue
    @ScaledMetric(relativeTo: .body) private var baseSize: CGFloat = 17
    private var textStyle: ArchiveTextStyle {
        ArchiveTextStyle(
            font: ArchiveReaderFont(rawValue: fontRaw) ?? .serif,
            size: ArchiveReaderSize(rawValue: sizeRaw) ?? .standard,
            spacing: ArchiveReaderSpacing(rawValue: spacingRaw) ?? .standard,
            base: baseSize
        )
    }

    @State private var repairedDocument: WebPageArchiveDocument?
    private static func publishedDate(_ value: String) -> Date? {
        let plain = ISO8601DateFormatter()
        if let date = plain.date(from: value) { return date }
        plain.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return plain.date(from: value)
    }
    private var document: WebPageArchiveDocument { repairedDocument ?? request.page.document }
    private var needsRepair: Bool { WebPageArchiveService.needsRenderedContent(title: document.title, paragraphs: document.paragraphs) }

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if let heroImage {
                        Image(uiImage: heroImage)
                            .resizable()
                            .scaledToFill()
                            .frame(maxWidth: .infinity)
                            .frame(height: 240)
                            .clipped()
                            .padding(.bottom, 20)
                    }
                    VStack(alignment: .leading, spacing: 14) {
                        Text(document.title)
                            .font(textStyle.title)
                        HStack(spacing: 6) {
                            if let siteName = document.siteName {
                                Text(siteName)
                            }
                            if let byline = document.byline {
                                Text("•")
                                Text(byline)
                            }
                        }
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.secondary)
                        if let published = document.publishedAt, let date = Self.publishedDate(published) {
                            Text("Published \(date.formatted(date: .long, time: .omitted))")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Text("Archived \(document.fetchedAt.formatted(date: .long, time: .omitted))")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                        Divider()
                        .padding(.vertical, 6)
                        if needsRepair {
                            Text("Waiting for the website to load its content below.")
                                .font(.subheadline).foregroundStyle(.secondary)
                        }
                        if document.blocks != nil && !needsRepair {
                            ArchivedPageBlocksView(document: document, root: request.page.extractionRoot, style: textStyle)
                        } else {
                            VStack(alignment: .leading, spacing: 0) {
                                ForEach(Array((needsRepair ? [] : document.paragraphs).enumerated()), id: \.offset) { index, paragraph in
                                    Text(paragraph)
                                        .font(textStyle.body())
                                        .lineSpacing(textStyle.lineSpacing)
                                        .padding(.bottom, 8)
                                        .id(index)
                                }
                            }
                            .scrollTargetLayout()
                        }
                        Divider()
                        .padding(.vertical, 10)
                        if let source = URL(string: document.sourceURL) {
                            Text("Source: \(source.absoluteString)")
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                                .textSelection(.enabled)
                            ArchivedWebsitePreview(url: source, recoverContent: needsRepair ? { (html: String, loadedURL: URL) async -> Bool in
                                guard LinkeeperImport.identity(for: loadedURL) == LinkeeperImport.identity(for: source) else { return false }
                                let preserved = heroImage?.jpegData(compressionQuality: 0.85)
                                guard let repaired = await model.repairWebPageArchive(entry: request.entry, html: html, sourceURL: source, preservedImage: preserved) else { return false }
                                repairedDocument = repaired
                                return true
                            } : nil)
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.bottom, 32)
                }
            }
            .scrollPosition(id: $scrollID, anchor: .top)
            .onChange(of: scrollID) { _, value in
                positionSave?.cancel()
                positionSave = Task {
                    try? await Task.sleep(for: .seconds(1.2))
                    guard !Task.isCancelled else { return }
                    await model.saveReadingState(entryID: request.entry.id, page: value ?? 0)
                }
            }
            .scrollEdgeEffectStyle(.soft, for: .all)
            .background(Color(.systemBackground))
            .navigationTitle("Saved Page")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    Menu {
                        Menu {
                            Picker("Font", selection: $fontRaw) {
                                ForEach(ArchiveReaderFont.allCases) { Text($0.title).tag($0.rawValue) }
                            }
                            Picker("Size", selection: $sizeRaw) {
                                ForEach(ArchiveReaderSize.allCases) { Text($0.title).tag($0.rawValue) }
                            }
                            Picker("Line Spacing", selection: $spacingRaw) {
                                ForEach(ArchiveReaderSpacing.allCases) { Text($0.title).tag($0.rawValue) }
                            }
                            Button("Reset Text Style", systemImage: "arrow.counterclockwise") {
                                fontRaw = ArchiveReaderFont.serif.rawValue
                                sizeRaw = ArchiveReaderSize.standard.rawValue
                                spacingRaw = ArchiveReaderSpacing.standard.rawValue
                            }
                        } label: {
                            Label("Text", systemImage: "textformat.size")
                        }
                        Button {
                            if let url = URL(string: document.sourceURL) {
                                openURL(url)
                            }
                        } label: {
                            Label("Open Original Online", systemImage: "safari")
                        }
                        Button {
                            UIPasteboard.general.string = document.sourceURL
                            model.statusMessage = "Source URL copied."
                        } label: {
                            Label("Copy Source URL", systemImage: "doc.on.doc")
                        }
                        if document.product != nil, document.store == nil {
                            Button {
                                Task {
                                    if await model.saveWebPageArchiveAsProduct(request.entry) != nil { dismiss() }
                                }
                            } label: {
                                Label("Save as Product", systemImage: "bag")
                            }
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                    .accessibilityLabel("Page Archive Options")
                }
            }
        }
        .scrollEdgeEffectStyle(.soft, for: .all)
        .task {
            if heroImage == nil, let heroURL = request.page.heroURL {
                heroImage = UIImage(contentsOfFile: heroURL.path)
            }
            if heroImage == nil, let thumbnailURL = await model.thumbnailURL(for: request.entry) {
                heroImage = UIImage(contentsOfFile: thumbnailURL.path)
            }
            if scrollID == nil, let saved = request.entry.lastPageIndex, saved > 0 {
                try? await Task.sleep(for: .milliseconds(400))
                scrollID = saved
            }
        }
        .onDisappear {
            positionSave?.cancel()
            if let scrollID {
                let entryID = request.entry.id
                Task { await model.saveReadingState(entryID: entryID, page: scrollID) }
            }
            request.page.removeExtractedFiles()
        }
    }
}

struct ArchivedWebsitePreview: View {
    let url: URL
    var recoverContent: ((String, URL) async -> Bool)? = nil
    @Environment(\.openURL) private var openURL
    @AppStorage("privacy.fetchLinkPreviews") private var fetchLinkPreviews = true
    @State private var explicitlyLoaded = false
    @State private var retry = 0
    @State private var loadFailed = false
    @State private var page: WebPage = {
        var configuration = WebPage.Configuration()
        configuration.websiteDataStore = .nonPersistent()
        return WebPage(configuration: configuration)
    }()

    private var canLoad: Bool { fetchLinkPreviews || explicitlyLoaded }
    private var validURL: Bool { ["http", "https"].contains(url.scheme?.lowercased() ?? "") && url.host != nil }

    var body: some View {
        if validURL {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Live website").font(.subheadline.weight(.semibold))
                        Text(url.host ?? "").font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button { openURL(url) } label: {
                        Label("Open", systemImage: "safari").frame(minHeight: 44)
                    }
                    .buttonStyle(.glass)
                    .accessibilityLabel("Open full page in browser")
                }
                Group {
                    if canLoad && !loadFailed {
                        WebView(page)
                            .webViewBackForwardNavigationGestures(.disabled)
                            .webViewLinkPreviews(.disabled)
                            .accessibilityIdentifier("ArchivedWebsiteWebView")
                    } else {
                        VStack(spacing: 12) {
                            Image(systemName: "globe").font(.largeTitle).foregroundStyle(.secondary)
                            Text(loadFailed ? "Website preview unavailable" : "Website preview")
                                .font(.subheadline.weight(.medium))
                            Button(loadFailed ? "Retry" : "Load Preview") {
                                loadFailed = false
                                explicitlyLoaded = true
                                retry += 1
                            }.buttonStyle(.bordered)
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
                .frame(height: 300)
                .background(Color(.secondarySystemGroupedBackground))
                .clipShape(RoundedRectangle(cornerRadius: 16))
                .shadow(color: .black.opacity(0.06), radius: 8, y: 3)
                if recoverContent != nil {
                    Button("Retry Saving Page") { retry += 1 }
                        .buttonStyle(.bordered)
                }
                Text("Live preview · saved contents above remain available offline.")
                    .font(.caption2).foregroundStyle(.secondary)
            }
            .accessibilityIdentifier("ArchivedWebsitePreview")
            .task(id: "\(url.absoluteString)|\(canLoad)|\(retry)") {
                guard canLoad else { page.stopLoading(); return }
                do {
                    #if DEBUG
                    if ProcessInfo.processInfo.arguments.contains("-ui-testing"),
                       ProcessInfo.processInfo.environment["UI_TEST_ARCHIVED_WEB_PREVIEW"] == "1" {
                        for try await _ in page.load(html: "<html><meta name='viewport' content='width=device-width'><body style='font-family:system-ui;padding:20px'><h2>Website preview</h2><p>Live website content appears here.</p></body></html>", baseURL: url) {}
                        return
                    }
                    #endif
                    for try await _ in page.load(url) { try Task.checkCancellation() }
                    if let recoverContent, let renderedURL = page.url,
                       renderedURL.host?.lowercased().replacingOccurrences(of: "www.", with: "") == url.host?.lowercased().replacingOccurrences(of: "www.", with: "") {
                        for _ in 0..<30 {
                            try Task.checkCancellation()
                            guard let currentURL = page.url,
                                  LinkeeperImport.identity(for: currentURL) == LinkeeperImport.identity(for: renderedURL) else { break }
                            if let html = try await page.callJavaScript(WebPageArchiveService.renderedHTMLScript) as? String,
                               !WebPageArchiveService.needsRenderedContent(title: WebPageArchiveService.extractTitle(from: html) ?? "", paragraphs: WebPageArchiveService.extractParagraphs(from: html)),
                               await recoverContent(html, url) { break }
                            try await Task.sleep(for: .seconds(1))
                        }
                    }
                } catch {
                    if !Task.isCancelled { loadFailed = true }
                }
            }
            .onDisappear { page.stopLoading() }
        }
    }
}
