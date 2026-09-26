import SwiftUI

/// The manga detail screen for a browsed source item. Shows the series and its
/// chapters, and lets the user download a chapter into the vault's manga shelf.
struct MangaSourceItemDetailView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var model: VaultViewModel
    let item: MangaSourceItem
    let source: MangaSource

    @State private var chapters: [MangaSourceChapter] = []
    @State private var isLoading = true
    @State private var errorMessage: String?
    @State private var importingChapter: MangaSourceChapter?
    @State private var isImporting = false
    @State private var isAddingWholeSeries = false

    var body: some View {
        NavigationStack {
            List {
                headerSection
                if isLoading {
                    Section { ProgressView("Loading chapters…") }
                } else if let errorMessage {
                    Section { Text(errorMessage).foregroundStyle(.red) }
                } else if chapters.isEmpty {
                    Section { Text("No downloadable chapters for \"\(item.title)\".").foregroundStyle(.secondary) }
                } else {
                    Section("Chapters") {
                        ForEach(chapters) { chapter in
                            Button {
                                importingChapter = chapter
                            } label: {
                                HStack {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(chapter.chapter.map { "Chapter \($0)" } ?? chapter.title ?? "Chapter")
                                            .font(.headline)
                                        if let title = chapter.title, !title.isEmpty {
                                            Text(title).font(.caption).foregroundStyle(.secondary)
                                        }
                                    }
                                    Spacer()
                                    Image(systemName: "arrow.down.circle")
                                        .foregroundStyle(.tint)
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle(item.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Close") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        Task { await addWholeSeries() }
                    } label: {
                        Label("Add Manga", systemImage: "plus")
                    }
                    .disabled(isAddingWholeSeries)
                }
            }
            .task { await loadChapters() }
            .overlay {
                if let importingChapter {
                    importingOverlay(chapter: importingChapter)
                }
            }
        }
    }

    private func addWholeSeries() async {
        guard !isAddingWholeSeries else { return }
        isAddingWholeSeries = true
        defer { isAddingWholeSeries = false }
        let added = await model.queueMangaImport(item: item, source: source)
        if added != nil {
            // Close the sheet immediately; the series is registered as a queued
            // download and the manga shelf fills in as chapters arrive.
            dismiss()
        }
    }

    private var headerSection: some View {
        Section {
            HStack(alignment: .top, spacing: 12) {
                AsyncImage(url: item.coverURL) { phase in
                    switch phase {
                    case .success(let image):
                        image.resizable().scaledToFill()
                    default:
                        ZStack { Color(.secondarySystemBackground); Image(systemName: "book.closed") }
                    }
                }
                .frame(width: 92, height: 128)
                .clipShape(RoundedRectangle(cornerRadius: 8))
                VStack(alignment: .leading, spacing: 6) {
                    Text(item.title).font(.headline)
                    if let subtitle = item.subtitle { Text(subtitle).font(.subheadline).foregroundStyle(.secondary) }
                    if let status = item.status { Text(status.capitalized).font(.caption).foregroundStyle(.secondary) }
                    if !item.tags.isEmpty {
                        Text(item.tags.prefix(4).joined(separator: " · "))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                }
            }
        }
    }

    private func importingOverlay(chapter: MangaSourceChapter) -> some View {
        ZStack {
            Color.black.opacity(0.4).ignoresSafeArea()
            ProgressView("Downloading chapter…")
                .padding(24)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
        }
        .task {
            guard !isImporting else { return }
            isImporting = true
            let imported = await model.importSourceChapter(chapter, item: item, source: source)
            isImporting = false
            importingChapter = nil
            if imported != nil { dismiss() }
        }
    }

    private func loadChapters() async {
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }
        do {
            guard let adapter = MangaSourceRegistry.adapter(for: source) else {
                errorMessage = "This source has no live adapter yet."
                return
            }
            chapters = try await adapter.chapters(for: item)
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
