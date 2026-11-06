import SwiftUI

struct StoreLinkArchiveView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    let request: WebPageArchiveRequest

    @State private var images: [UIImage] = []

    private var document: WebPageArchiveDocument { request.page.document }
    private var listing: StoreListing? { document.store }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    gallery
                    VStack(alignment: .leading, spacing: 8) {
                        if let brand = listing?.brand {
                            Text(brand.uppercased())
                                .font(.caption.weight(.semibold))
                                .tracking(0.6)
                                .foregroundStyle(.secondary)
                        }
                        Text(listing?.itemName ?? document.title)
                            .font(.title2.weight(.semibold))
                        if let listing, let price = StoreLinkArchiveService.priceText(listing) {
                            Text(price).font(.title.weight(.bold))
                        }
                        details
                        if let summary = listing?.summary, !summary.isEmpty {
                            Text(summary)
                                .font(.body)
                                .foregroundStyle(.secondary)
                                .padding(.top, 4)
                        }
                        Text("Saved \(document.fetchedAt.formatted(date: .abbreviated, time: .omitted))")
                            .font(.footnote)
                            .foregroundStyle(.tertiary)
                            .padding(.top, 8)
                    }
                    .padding(.horizontal, 20)
                }
                .padding(.bottom, 40)
            }
            .scrollEdgeEffectStyle(.soft, for: .all)
            .navigationTitle(listing?.storeName ?? document.siteName ?? "Store Link")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Done") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    if let url = URL(string: document.sourceURL) {
                        Button { openURL(url) } label: { Label("Open Listing", systemImage: "safari") }
                    }
                }
            }
            .task { await loadImages() }
            .onDisappear { request.page.removeExtractedFiles() }
        }
    }

    @ViewBuilder
    private var gallery: some View {
        if !images.isEmpty {
            TabView {
                ForEach(images.indices, id: \.self) { index in
                    Image(uiImage: images[index])
                        .resizable()
                        .scaledToFit()
                        .frame(maxWidth: .infinity)
                }
            }
            .tabViewStyle(.page)
            .frame(height: 420)
            .background(Color(.secondarySystemBackground))
        }
    }

    @ViewBuilder
    private var details: some View {
        let rows = [("Size", listing?.size), ("Condition", listing?.condition), ("Category", listing?.category)]
            .compactMap { label, value in value.map { (label, $0) } }
        if !rows.isEmpty {
            VStack(spacing: 0) {
                ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                    HStack {
                        Text(row.0).foregroundStyle(.secondary)
                        Spacer()
                        Text(row.1)
                    }
                    .font(.subheadline)
                    .padding(.vertical, 10)
                    if index < rows.count - 1 { Divider() }
                }
            }
            .padding(.horizontal, 14)
            .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 14))
            .padding(.top, 6)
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
            paths.prefix(10).compactMap { path -> UIImage? in
                guard let data = try? Data(contentsOf: root.appendingPathComponent(path)) else { return nil }
                return UIImage(data: data)
            }
        }.value
        images = loaded
    }
}
