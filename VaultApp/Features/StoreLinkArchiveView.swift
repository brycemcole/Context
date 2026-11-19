import SwiftUI

/// Offline product card for a `.contextstore` archive, laid out like an
/// archived social post: the store as the author, the product photos as the
/// media, then the shopping details captured when the page was saved.
struct StoreLinkArchiveView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var model: VaultViewModel
    let request: WebPageArchiveRequest

    @State private var images: [UIImage] = []
    @State private var selectedImage = 0
    @State private var sourceURL: URL?

    private var document: WebPageArchiveDocument { request.page.document }
    private var listing: StoreListing {
        document.store ?? StoreListing(itemName: document.title, storeName: document.siteName)
    }
    private var originalURL: URL? { URL(string: document.sourceURL) }
    private var storeName: String {
        listing.storeName ?? originalURL.map(WebPageArchiveService.displayHost(for:)) ?? "Store"
    }
    private var liveEntry: VaultEntry { model.entry(withID: request.entry.id) ?? request.entry }

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 18) {
                    storeHeader
                    gallery
                    titleBlock
                    if let sizes = listing.sizes, !sizes.isEmpty {
                        optionSection("Sizes", values: sizes, unavailable: Set(listing.soldOutSizes ?? []))
                    }
                    if let colors = listing.colors, !colors.isEmpty {
                        optionSection(colors.count == 1 ? "Colour" : "Colours", values: colors, unavailable: [])
                    }
                    details
                    if let summary = listing.summary, !summary.isEmpty {
                        Text(summary)
                            .font(.body)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    if let originalURL {
                        Button {
                            sourceURL = originalURL
                        } label: {
                            Label("View Original on \(storeName)", systemImage: "safari")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.glassProminent)
                        .controlSize(.large)
                        Button {
                            UIPasteboard.general.url = originalURL
                            model.statusMessage = "Product link copied."
                        } label: {
                            Label("Copy Product Link", systemImage: "link")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.glass)
                        .controlSize(.large)
                    }
                }
                .padding(18)
                .frame(maxWidth: 760)
                .frame(maxWidth: .infinity)
            }
            .background(Color(.systemGroupedBackground))
            .scrollEdgeEffectStyle(.soft, for: .all)
            .navigationTitle("Saved Product")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) { manageMenu }
            }
            .task { await loadImages() }
            .onDisappear { request.page.removeExtractedFiles() }
            .sheet(isPresented: Binding(get: { sourceURL != nil }, set: { if !$0 { sourceURL = nil } })) {
                if let sourceURL {
                    InAppSafariView(url: sourceURL).ignoresSafeArea()
                }
            }
        }
    }

    private var manageMenu: some View {
        let entry = liveEntry
        return Menu {
            Button {
                model.setFavorite(!entry.favorite, for: entry)
            } label: {
                Label(entry.favorite ? "Unfavorite" : "Favorite", systemImage: entry.favorite ? "star.slash" : "star")
            }
            if let originalURL {
                Button {
                    UIPasteboard.general.url = originalURL
                    model.statusMessage = "Product link copied."
                } label: {
                    Label("Copy Product Link", systemImage: "doc.on.doc")
                }
            }
            Button(role: .destructive) {
                model.moveToTrash(entryIDs: [entry.id])
                dismiss()
            } label: {
                Label("Move to Trash", systemImage: "trash")
            }
        } label: {
            Image(systemName: "ellipsis.circle")
        }
        .accessibilityLabel("More options")
    }

    /// The store stands where a post's author would: monogram, name, host,
    /// and the date it was saved, with a "Product" pill in place of the
    /// platform pill.
    private var storeHeader: some View {
        HStack(alignment: .center, spacing: 12) {
            Text(String(storeName.prefix(1)).uppercased())
                .font(.title2.weight(.semibold))
                .foregroundStyle(.secondary)
                .frame(width: 52, height: 52)
                .background(.secondary.opacity(0.14), in: Circle())
            VStack(alignment: .leading, spacing: 2) {
                Text(storeName)
                    .font(.headline)
                if let host = originalURL?.host {
                    Text(host.replacingOccurrences(of: "www.", with: ""))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                Text("Saved \(document.fetchedAt.formatted(date: .abbreviated, time: .shortened))")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
            Spacer()
            Label("Product", systemImage: "bag.fill")
                .font(.caption.bold())
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(.secondary.opacity(0.12), in: Capsule())
        }
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private var gallery: some View {
        if !images.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Label(
                        "\(images.count) photo\(images.count == 1 ? "" : "s")",
                        systemImage: "photo.on.rectangle.angled"
                    )
                    .font(.subheadline.weight(.semibold))
                    Spacer()
                    Text(images.count > 1 ? "\(selectedImage + 1) of \(images.count) · Saved offline" : "Saved offline")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                TabView(selection: $selectedImage) {
                    ForEach(images.indices, id: \.self) { index in
                        Image(uiImage: images[index])
                            .resizable()
                            .scaledToFit()
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .tag(index)
                            .accessibilityLabel("Product photo \(index + 1) of \(images.count)")
                    }
                }
                .tabViewStyle(.page(indexDisplayMode: images.count > 1 ? .automatic : .never))
                .frame(height: 440)
                .background(Color(.secondarySystemGroupedBackground))
                .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                .overlay(alignment: .topLeading) { badges.padding(12) }
            }
        }
    }

    @ViewBuilder
    private var badges: some View {
        HStack(spacing: 6) {
            if let percent = listing.discountPercent {
                Text("−\(percent)%")
                    .font(.caption.bold())
                    .foregroundStyle(.white)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(.red, in: Capsule())
            }
            if listing.isSoldOut {
                Text("Sold Out")
                    .font(.caption.bold())
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(.ultraThinMaterial, in: Capsule())
            }
        }
    }

    private var titleBlock: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let brand = listing.brand {
                Text(brand.uppercased())
                    .font(.caption.weight(.semibold))
                    .tracking(0.8)
                    .foregroundStyle(.secondary)
            }
            Text(listing.itemName)
                .font(.title2.weight(.semibold))
                .textSelection(.enabled)
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                if let price = StoreLinkArchiveService.priceText(listing) {
                    Text(price)
                        .font(.title3.weight(.bold))
                        .foregroundStyle(listing.isOnSale ? Color.red : Color.primary)
                }
                if let original = StoreLinkArchiveService.originalPriceText(listing) {
                    Text(original)
                        .font(.subheadline)
                        .strikethrough()
                        .foregroundStyle(.secondary)
                        .accessibilityLabel("was \(original)")
                }
            }
            if let availability = listing.availability {
                Label {
                    Text(availability)
                } icon: {
                    Circle()
                        .fill(listing.isSoldOut ? Color.red : Color.green)
                        .frame(width: 7, height: 7)
                }
                .font(.footnote.weight(.medium))
                .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func optionSection(_ title: String, values: [String], unavailable: Set<String>) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.subheadline.weight(.semibold))
            StoreChipFlow(spacing: 8) {
                ForEach(values, id: \.self) { value in
                    let soldOut = unavailable.contains(value)
                    Text(value)
                        .font(.subheadline)
                        .strikethrough(soldOut)
                        .foregroundStyle(soldOut ? .tertiary : .primary)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(Color(.secondarySystemGroupedBackground), in: Capsule())
                        .accessibilityLabel(soldOut ? "\(value), sold out" : value)
                }
            }
        }
    }

    @ViewBuilder
    private var details: some View {
        let rating = listing.rating.map { value in
            listing.ratingCount.map { "\(value) ★ (\($0))" } ?? "\(value) ★"
        }
        let rows = [
            ("Category", listing.category), ("Material", listing.material), ("Condition", listing.condition),
            ("Size", listing.size), ("Seller", listing.seller), ("Rating", rating), ("SKU", listing.sku),
        ].compactMap { label, value in value.map { (label, $0) } }
        if !rows.isEmpty {
            VStack(spacing: 0) {
                ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                    HStack(alignment: .firstTextBaseline) {
                        Text(row.0).foregroundStyle(.secondary)
                        Spacer(minLength: 16)
                        Text(row.1).multilineTextAlignment(.trailing).textSelection(.enabled)
                    }
                    .font(.subheadline)
                    .padding(.vertical, 11)
                    if index < rows.count - 1 { Divider() }
                }
            }
            .padding(.horizontal, 14)
            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
    }

    private func loadImages() async {
        let root = request.page.extractionRoot
        var paths: [String] = []
        if let lead = document.leadImagePath { paths.append(lead) }
        for block in document.blocks ?? [] where block.kind == .image {
            if let path = block.imagePath, !paths.contains(path) { paths.append(path) }
        }
        let loaded = await Task.detached(priority: .userInitiated) {
            paths.prefix(12).compactMap { path -> UIImage? in
                guard let data = try? Data(contentsOf: root.appendingPathComponent(path)) else { return nil }
                return UIImage(data: data)?.preparingThumbnail(of: CGSize(width: 1_600, height: 1_600))
            }
        }.value
        images = loaded
    }
}

/// Wraps size and colour chips onto as many lines as they need.
struct StoreChipFlow: Layout {
    var spacing: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rows = arrange(subviews, width: proposal.width ?? .infinity)
        let height = rows.last.map { $0.y + $0.height } ?? 0
        let width = rows.map(\.width).max() ?? 0
        return CGSize(width: proposal.width ?? width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for row in arrange(subviews, width: bounds.width) {
            var x = bounds.minX
            for index in row.indices {
                let size = subviews[index].sizeThatFits(.unspecified)
                subviews[index].place(at: CGPoint(x: x, y: bounds.minY + row.y), proposal: ProposedViewSize(size))
                x += size.width + spacing
            }
        }
    }

    private struct Row { var indices: [Int] = []; var y: CGFloat = 0; var width: CGFloat = 0; var height: CGFloat = 0 }

    private func arrange(_ subviews: Subviews, width: CGFloat) -> [Row] {
        var rows: [Row] = [Row()]
        for index in subviews.indices {
            let size = subviews[index].sizeThatFits(.unspecified)
            var row = rows[rows.count - 1]
            if !row.indices.isEmpty, row.width + spacing + size.width > width {
                let y = row.y + row.height + spacing
                rows.append(Row(y: y))
                row = rows[rows.count - 1]
            }
            row.width += (row.indices.isEmpty ? 0 : spacing) + size.width
            row.height = max(row.height, size.height)
            row.indices.append(index)
            rows[rows.count - 1] = row
        }
        return rows.filter { !$0.indices.isEmpty }
    }
}
