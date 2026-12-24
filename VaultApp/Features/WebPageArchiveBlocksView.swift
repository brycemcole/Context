import SwiftUI
import ImageIO

private enum ArchiveImageLoader {
    static func downsample(_ url: URL, maxPixel: CGFloat) -> UIImage? {
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(url as CFURL, options) else { return nil }
        let thumb = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel
        ] as CFDictionary
        return CGImageSourceCreateThumbnailAtIndex(source, 0, thumb).map { UIImage(cgImage: $0) }
    }
}

struct ArchivedImageView: View {
    let url: URL
    var maxPixel: CGFloat = 1_400
    var contentMode: ContentMode = .fit
    var aspect: CGFloat? = nil
    @State private var image: UIImage?

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image).resizable().aspectRatio(contentMode: contentMode)
            } else {
                Rectangle().fill(Color(.secondarySystemFill)).aspectRatio(aspect ?? 1.6, contentMode: .fit)
            }
        }
        .task(id: url) {
            let target = url
            let size = maxPixel
            image = await Task.detached(priority: .userInitiated) {
                ArchiveImageLoader.downsample(target, maxPixel: size)
            }.value
        }
    }
}

private struct ArchivedImageZoom: View {
    let url: URL
    @Environment(\.dismiss) private var dismiss
    @State private var scale: CGFloat = 1
    @State private var base: CGFloat = 1

    var body: some View {
        NavigationStack {
            ScrollView([.horizontal, .vertical]) {
                ArchivedImageView(url: url, maxPixel: 3_200)
                    .frame(width: UIScreen.main.bounds.width * scale)
                    .gesture(
                        MagnifyGesture()
                            .onChanged { scale = min(6, max(1, base * $0.magnification)) }
                            .onEnded { _ in base = scale }
                    )
                    .onTapGesture(count: 2) {
                        withAnimation(.spring(duration: 0.3)) { scale = scale > 1 ? 1 : 2.5; base = scale }
                    }
            }
            .background(Color(.systemBackground))
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } } }
            .navigationBarTitleDisplayMode(.inline)
        }
    }
}

enum ArchiveReaderFont: String, CaseIterable, Identifiable {
    case serif, system, rounded, mono
    var id: String { rawValue }
    var title: String {
        switch self {
        case .serif: "Serif"
        case .system: "Sans"
        case .rounded: "Rounded"
        case .mono: "Mono"
        }
    }
    var design: Font.Design {
        switch self {
        case .serif: .serif
        case .system: .default
        case .rounded: .rounded
        case .mono: .monospaced
        }
    }
}

enum ArchiveReaderSize: Int, CaseIterable, Identifiable {
    case small, standard, large, larger, largest
    var id: Int { rawValue }
    var title: String {
        switch self {
        case .small: "Small"
        case .standard: "Standard"
        case .large: "Large"
        case .larger: "Larger"
        case .largest: "Largest"
        }
    }
    var scale: CGFloat { [0.86, 1, 1.15, 1.3, 1.5][rawValue] }
}

enum ArchiveReaderSpacing: Int, CaseIterable, Identifiable {
    case tight, standard, relaxed, loose
    var id: Int { rawValue }
    var title: String {
        switch self {
        case .tight: "Tight"
        case .standard: "Standard"
        case .relaxed: "Relaxed"
        case .loose: "Loose"
        }
    }
    var factor: CGFloat { [0.25, 0.3, 0.5, 0.75][rawValue] }
}

struct ArchiveTextStyle: Equatable {
    var font: ArchiveReaderFont = .serif
    var size: ArchiveReaderSize = .standard
    var spacing: ArchiveReaderSpacing = .standard
    var base: CGFloat = 17

    var bodySize: CGFloat { base * size.scale }
    var lineSpacing: CGFloat { bodySize * spacing.factor }
    func body(italic: Bool = false) -> Font {
        let value = Font.system(size: bodySize, design: font.design)
        return italic ? value.italic() : value
    }
    func heading(level: Int) -> Font {
        .system(size: bodySize * (level <= 2 ? 1.22 : 1.06), weight: .bold, design: font.design)
    }
    var title: Font { .system(size: bodySize * 1.45, weight: .bold, design: font.design) }
    var code: Font { .system(size: bodySize * 0.8, design: .monospaced) }
    var table: Font { .system(size: bodySize * 0.8) }
    var caption: Font { .system(size: bodySize * 0.72) }
}

struct ArchivedPageBlocksView: View {
    let document: WebPageArchiveDocument
    let root: URL
    var style = ArchiveTextStyle()
    @State private var zoomed: URL?

    private var blocks: [WebPageBlock] { document.blocks ?? [] }

    private enum RenderItem { case single(WebPageBlock), grid([WebPageBlock]) }

    private static let smallImageWidth = 240

    private func isSmallImage(_ block: WebPageBlock) -> Bool {
        block.kind == .image && (block.displayWidth ?? Int.max) <= Self.smallImageWidth
    }

    /// Runs of small images came from a grid or gallery on the page, so they
    /// stay together as tiles.
    private var renderItems: [RenderItem] {
        var items: [RenderItem] = []
        var run: [WebPageBlock] = []
        func flush() {
            if run.count >= 2 { items.append(.grid(run)) } else { items += run.map { .single($0) } }
            run = []
        }
        for block in blocks {
            if isSmallImage(block) { run.append(block) } else { flush(); items.append(.single(block)) }
        }
        flush()
        return items
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let product = document.product { productDetails(product) }
            ForEach(Array(renderItems.enumerated()), id: \.offset) { index, item in
                Group {
                    switch item {
                    case .single(let block): blockView(block)
                    case .grid(let tiles): imageGrid(tiles)
                    }
                }
                .id(index)
            }
        }
        .scrollTargetLayout()
        .fullScreenCover(item: Binding(get: { zoomed.map(ZoomItem.init) }, set: { zoomed = $0?.url })) {
            ArchivedImageZoom(url: $0.url)
        }
    }

    private struct ZoomItem: Identifiable { let url: URL; var id: URL { url } }

    private func attributed(_ block: WebPageBlock) -> AttributedString {
        if let markdown = block.markdown,
           let value = try? AttributedString(markdown: markdown, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)) {
            return value
        }
        return AttributedString(block.text ?? "")
    }

    private func attributed(_ markdown: String) -> AttributedString {
        (try? AttributedString(markdown: markdown, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(markdown)
    }

    @ViewBuilder
    private func blockView(_ block: WebPageBlock) -> some View {
        switch block.kind {
        case .heading:
            let level = block.level ?? 2
            Text(block.text ?? "")
                .font(style.heading(level: level))
                .padding(.top, level <= 2 ? 26 : 18)
                .padding(.bottom, 8)
                .accessibilityAddTraits(.isHeader)
        case .paragraph:
            Text(attributed(block))
                .font(style.body())
                .lineSpacing(style.lineSpacing)
                .padding(.bottom, 14)
                .textSelection(.enabled)
        case .quote:
            HStack(alignment: .top, spacing: 12) {
                RoundedRectangle(cornerRadius: 2).fill(Color.accentColor.opacity(0.7)).frame(width: 3)
                Text(attributed(block))
                    .font(style.body(italic: true))
                    .foregroundStyle(.secondary)
                    .lineSpacing(style.lineSpacing)
            }
            .padding(.vertical, 6)
            .padding(.bottom, 10)
        case .list, .orderedList:
            VStack(alignment: .leading, spacing: 7) {
                ForEach(Array((block.items ?? []).enumerated()), id: \.offset) { index, item in
                    let depth = item.prefix(while: { $0 == " " }).count / 2
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(block.kind == .orderedList ? "\(index + 1)." : "•")
                            .font(style.body()).foregroundStyle(.secondary)
                            .frame(minWidth: 18, alignment: .trailing)
                        Text(attributed(item.trimmingCharacters(in: .whitespaces)))
                            .font(style.body()).lineSpacing(style.lineSpacing)
                    }
                    .padding(.leading, CGFloat(depth) * 18)
                }
            }
            .padding(.bottom, 14)
        case .code:
            ScrollView(.horizontal, showsIndicators: false) {
                Text(block.text ?? "")
                    .font(style.code)
                    .padding(12)
                    .textSelection(.enabled)
            }
            .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 10))
            .padding(.bottom, 14)
        case .table:
            tableView(block)
        case .image:
            imageView(block)
        case .embed:
            if let value = block.url, let link = URL(string: value) {
                Link(destination: link) {
                    HStack(spacing: 10) {
                        Image(systemName: "play.rectangle.on.rectangle")
                        VStack(alignment: .leading, spacing: 2) {
                            Text(block.text ?? "Embedded content").font(.subheadline.weight(.semibold))
                            Text(link.host ?? "").font(style.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Image(systemName: "arrow.up.right").font(.caption)
                    }
                    .padding(12)
                    .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12))
                }
                .padding(.bottom, 14)
            }
        case .rule:
            Divider().padding(.vertical, 12)
        }
    }

    private func aspect(of block: WebPageBlock) -> CGFloat? {
        guard let width = block.width, let height = block.height, width > 0, height > 0 else { return nil }
        return CGFloat(width) / CGFloat(height)
    }

    private func imageGrid(_ tiles: [WebPageBlock]) -> some View {
        let widths = tiles.compactMap(\.displayWidth).sorted()
        let median = CGFloat(widths.isEmpty ? 120 : widths[widths.count / 2])
        let columns = min(4, max(2, Int(340 / max(median, 80))))
        return VStack(alignment: .leading, spacing: 6) {
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8, alignment: .top), count: columns), alignment: .leading, spacing: 8) {
                ForEach(Array(tiles.enumerated()), id: \.offset) { _, tile in
                    if let path = tile.imagePath {
                        let url = root.appendingPathComponent(path)
                        ArchivedImageView(url: url, maxPixel: 700, aspect: aspect(of: tile))
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                            .contentShape(Rectangle())
                            .onTapGesture { zoomed = url }
                            .accessibilityLabel(tile.alt ?? tile.caption ?? "Image")
                            .accessibilityAddTraits(.isImage)
                    }
                }
            }
            if let caption = tiles.compactMap(\.caption).first {
                Text(caption).font(style.caption).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 6)
        .padding(.bottom, 8)
    }

    private func imageView(_ block: WebPageBlock) -> some View {
        let cap: CGFloat? = block.displayWidth.flatMap { $0 < 340 ? CGFloat(max($0, 120)) : nil }
        return VStack(alignment: .leading, spacing: 6) {
            if let path = block.imagePath {
                let url = root.appendingPathComponent(path)
                ArchivedImageView(url: url, aspect: aspect(of: block))
                    .frame(maxWidth: cap ?? .infinity, alignment: .leading)
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                    .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.primary.opacity(0.06)))
                    .contentShape(Rectangle())
                    .onTapGesture { zoomed = url }
                    .accessibilityLabel(block.alt ?? block.caption ?? "Image")
                    .accessibilityAddTraits(.isImage)
            }
            if let caption = block.caption {
                Text(caption).font(style.caption).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 6)
        .padding(.bottom, 8)
    }

    private func tableView(_ block: WebPageBlock) -> some View {
        let rows = block.rows ?? []
        let columns = rows.map(\.count).max() ?? 0
        return ScrollView(.horizontal, showsIndicators: false) {
            Grid(alignment: .leading, horizontalSpacing: 0, verticalSpacing: 0) {
                ForEach(Array(rows.enumerated()), id: \.offset) { rowIndex, row in
                    let isHeader = rowIndex == 0 && block.headerRow == true
                    GridRow {
                        ForEach(0..<columns, id: \.self) { column in
                            Text(column < row.count ? row[column] : "")
                                .font(style.table.weight(isHeader ? .semibold : .regular))
                                .frame(minWidth: 84, maxWidth: 220, alignment: .leading)
                                .padding(.horizontal, 10).padding(.vertical, 8)
                                .background(isHeader ? Color(.tertiarySystemFill) : (rowIndex % 2 == 0 ? Color.clear : Color(.secondarySystemBackground).opacity(0.6)))
                        }
                    }
                }
            }
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.primary.opacity(0.1)))
            .clipShape(RoundedRectangle(cornerRadius: 8))
        }
        .padding(.bottom, 16)
    }

    private func priceText(_ product: WebPageProduct) -> String? {
        guard let price = product.price else { return nil }
        let code = ProductCurrency.resolve(product.currency, source: URL(string: document.sourceURL))
        func format(_ value: String) -> String {
            guard let code, let number = Double(value) else { return value }
            return number.formatted(.currency(code: code))
        }
        if let high = product.highPrice, high != price { return "\(format(price)) – \(format(high))" }
        return format(price)
    }

    private func productDetails(_ product: WebPageProduct) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if let brand = product.brand {
                Text(brand).font(.subheadline).foregroundStyle(.secondary)
            }
            HStack(alignment: .firstTextBaseline) {
                if let price = priceText(product) {
                    Text(price).font(.title2.weight(.bold))
                }
                Spacer()
                if let availability = product.availability {
                    Text(availability)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            if let variant = product.variantTitle ?? product.selectedColor {
                Text("Selected: \(variant)").font(.subheadline)
            }
            if let colors = product.colors, !colors.isEmpty {
                Text("Colors: \(colors.joined(separator: ", "))").font(.subheadline)
            }
            if let sizes = product.sizes, !sizes.isEmpty {
                Text("Sizes: \(sizes.joined(separator: ", "))").font(.subheadline)
            }
            HStack(spacing: 14) {
                if let rating = product.ratingValue {
                    Label(product.ratingCount.map { "\(rating) (\($0))" } ?? rating, systemImage: "star.fill")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                if let sku = product.sku {
                    Text("SKU \(sku)").font(.footnote).foregroundStyle(.secondary)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.bottom, 14)
        .overlay(alignment: .bottom) { Divider() }
        .padding(.bottom, 18)
    }
}
