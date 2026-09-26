import SwiftUI

/// The source-browsing screen for a single source. Shows the source's listings
/// (Home / Popular / Recently Added) and a search field, and lets the user
/// open a manga to pull its chapters into the vault.
struct MangaSourceDetailView: View {
    @ObservedObject var model: VaultViewModel
    let source: MangaSource

    @State private var selectedPill: MangaSourcePill = .home
    @State private var items: [MangaSourceItem] = []
    @State private var isLoading = false
    @State private var errorMessage: String?
    @State private var searchText = ""
    @State private var tappedItem: MangaSourceItem?

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 16) {
                pillBar
                if isLoading && items.isEmpty {
                    ProgressView("Loading…")
                        .frame(maxWidth: .infinity)
                        .padding(.top, 60)
                } else if let errorMessage {
                    ContentUnavailableView(
                        "Couldn't Load",
                        systemImage: "wifi.exclamationmark",
                        description: Text(errorMessage)
                    )
                    .padding(.top, 60)
                } else if !searchText.isEmpty {
                    searchResults
                } else {
                    itemsGrid
                }
            }
            .padding(.horizontal)
        }
        .navigationTitle(source.name)
        .navigationBarTitleDisplayMode(.large)
        .searchable(text: $searchText, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search \(source.name)")
        .task(id: "\(source.id)|\(selectedPill.rawValue)|\(searchText)") {
            await loadCurrent()
        }
        .sheet(item: $tappedItem) { item in
            MangaSourceItemDetailView(model: model, item: item, source: source)
        }
    }

    private var pillBar: some View {
        HStack(spacing: 8) {
            ForEach(MangaSourcePill.allCases) { pill in
                Button {
                    selectedPill = pill
                } label: {
                    Text(pill.title)
                        .font(.subheadline.weight(.semibold))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(
                            selectedPill == pill ? Color.accentColor : Color(.secondarySystemBackground),
                            in: Capsule()
                        )
                        .foregroundStyle(selectedPill == pill ? .white : .primary)
                }
            }
            Spacer()
        }
    }

    @ViewBuilder
    private var searchResults: some View {
        if items.isEmpty && !isLoading && errorMessage == nil {
            Text("No results for \"\(searchText)\"")
                .foregroundStyle(.secondary)
                .padding(.top, 40)
        } else {
            itemsGrid
        }
    }

    private var itemsGrid: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 110), spacing: 14)], spacing: 18) {
            ForEach(items) { item in
                Button { tappedItem = item } label: {
                    MangaSourceItemCell(item: item)
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func loadCurrent() async {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        isLoading = true
        errorMessage = nil
        defer { if !Task.isCancelled { isLoading = false } }
        do {
            if !query.isEmpty { try await Task.sleep(for: .milliseconds(450)) }
            try Task.checkCancellation()
        } catch { return }
        do {
            guard let adapter = MangaSourceRegistry.adapter(for: source),
                  source.kind != .unknown else {
                errorMessage = "This source has no live adapter yet. It may be protected by Cloudflare or not yet supported."
                items = []
                return
            }
            if !query.isEmpty {
                let result = try await adapter.search(query: query, page: 1)
                try Task.checkCancellation()
                items = result.items
            } else {
                let order: String
                switch selectedPill {
                case .home: order = "followedCount"
                case .popular: order = "rating"
                case .recentlyAdded: order = "createdAt"
                }
                let listing = MangaSourceListing(id: selectedPill.rawValue, name: selectedPill.title, order: order)
                let result = try await adapter.listingResults(listing: listing, page: 1)
                try Task.checkCancellation()
                items = result.items
            }
        } catch {
            guard !Task.isCancelled else { return }
            errorMessage = error.localizedDescription
        }
    }
}

private struct MangaSourceItemCell: View {
    let item: MangaSourceItem

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            AsyncImage(url: item.coverURL) { phase in
                switch phase {
                case .success(let image):
                    image.resizable().scaledToFill()
                case .failure:
                    placeholder
                case .empty:
                    ZStack { Color(.secondarySystemBackground); ProgressView() }
                @unknown default:
                    placeholder
                }
            }
            .frame(height: 150)
            .clipShape(RoundedRectangle(cornerRadius: 8))
            Text(item.title)
                .font(.footnote.weight(.medium))
                .lineLimit(2)
                .multilineTextAlignment(.leading)
        }
    }

    private var placeholder: some View {
        ZStack {
            Color(.secondarySystemBackground)
            Image(systemName: "book.closed")
                .foregroundStyle(.secondary)
        }
    }
}
