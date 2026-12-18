import Foundation
import FoundationModels
import UIKit
import UniformTypeIdentifiers
import ZIPFoundation

extension UTType {
    static let contextStore = UTType(
        exportedAs: "com.bryce.context.store",
        conformingTo: .archive
    )
}

/// The shopping details of a saved product page. Stored as `store` inside the
/// `page.json` of a `.contextstore` bundle, beside the page text and images,
/// so the listing still opens offline after the shop takes it down.
struct StoreListing: Codable, Equatable, Sendable {
    var itemName: String
    var brand: String?
    var category: String?
    var condition: String?
    /// One size named on the page, such as the size of a resale item.
    var size: String?
    var price: String?
    var currency: String?
    var seller: String?
    var storeName: String?
    var summary: String?
    /// The struck-through price when the item is on sale.
    var originalPrice: String? = nil
    var availability: String? = nil
    /// Every size the listing offers, in the shop's order.
    var sizes: [String]? = nil
    var soldOutSizes: [String]? = nil
    var colors: [String]? = nil
    var material: String? = nil
    var sku: String? = nil
    var rating: String? = nil
    var ratingCount: String? = nil

    var isOnSale: Bool {
        guard let price = price.flatMap(Double.init), let original = originalPrice.flatMap(Double.init) else { return false }
        return original > price
    }

    /// Whole-number percentage off the original price, when on sale.
    var discountPercent: Int? {
        guard isOnSale, let price = price.flatMap(Double.init), let original = originalPrice.flatMap(Double.init) else { return nil }
        let percent = Int(((original - price) / original * 100).rounded())
        return percent > 0 ? percent : nil
    }

    var isSoldOut: Bool {
        guard let availability = availability?.lowercased() else { return false }
        return ["out of stock", "sold out", "discontinued"].contains { availability.contains($0) }
    }
}

@Generable
private struct StoreScreening {
    @Guide(description: "True only when the page is a listing or product page where one specific item can be bought. False for articles, blogs, news, social media, search or category pages, and videos.")
    var isStoreListing: Bool
    @Guide(description: "Short name of the item for sale, such as 'Rick Owens Geobasket Sneakers'. Empty when not a listing.")
    var itemName: String
    @Guide(description: "Brand or designer. Empty when unknown.")
    var brand: String
    @Guide(description: "Item category such as Sneakers, Jacket, or Watch. Empty when unknown.")
    var category: String
    @Guide(description: "Condition such as New or Used, if stated. Empty when unknown.")
    var condition: String
    @Guide(description: "Size if the page names one size for this exact item. Empty when unknown.")
    var size: String
    @Guide(description: "Every size the page offers to choose from, exactly as written. Empty when none are listed.")
    var sizes: [String]
    @Guide(description: "Every colour the page offers to choose from, exactly as written. Empty when none are listed.")
    var colors: [String]
    @Guide(description: "The current price as a plain number such as 120.00, only when written in the evidence. Empty otherwise.")
    var price: String
    @Guide(description: "One factual sentence about the item. Never invent details not in the evidence.")
    var summary: String
}

enum StoreLinkArchiveService {
    static let fileExtension = "contextstore"

    private static let blockedHosts: Set<String> = [
        "instagram.com", "instagr.am", "x.com", "twitter.com", "facebook.com", "fb.com", "fb.watch",
        "threads.net", "threads.com", "tiktok.com", "reddit.com", "redd.it", "tumblr.com", "snapchat.com",
        "pinterest.com", "linkedin.com", "youtube.com", "youtu.be", "twitch.tv", "bsky.app", "discord.com",
        "t.me", "telegram.org", "whatsapp.com", "weibo.com", "vk.com", "mastodon.social", "wikipedia.org",
    ]

    static func isBlockedHost(_ url: URL) -> Bool {
        guard let host = url.host?.lowercased() else { return true }
        return blockedHosts.contains { host == $0 || host.hasSuffix("." + $0) }
    }

    /// Turns a freshly captured page archive into a product archive when the
    /// page sells one item. Any other page is left as an ordinary page archive.
    static func convert(
        _ archived: (payload: ImportPayload, document: WebPageArchiveDocument)
    ) async -> (payload: ImportPayload, document: WebPageArchiveDocument)? {
        guard let url = URL(string: archived.document.sourceURL), !isBlockedHost(url),
              !ShareAttachmentPolicy.isArchivablePostURL(url),
              let listing = await screen(archived.document, url: url) else { return nil }
        return try? storePayload(from: archived.payload, archiveData: archived.payload.data, document: archived.document, listing: listing)
    }

    /// Re-files a page archive saved before product archiving existed, using
    /// only what it already holds. Nothing is fetched.
    static func convertSavedPage(
        archiveData: Data,
        document: WebPageArchiveDocument,
        thumbnailData: Data?
    ) async -> (payload: ImportPayload, document: WebPageArchiveDocument)? {
        guard document.store == nil, let url = URL(string: document.sourceURL), !isBlockedHost(url),
              !ShareAttachmentPolicy.isArchivablePostURL(url),
              let listing = await screen(document, url: url) else { return nil }
        let template = ImportPayload(
            data: archiveData,
            originalName: "",
            contentType: .contextStore,
            kind: .document,
            capturedAt: document.fetchedAt,
            sourceURL: document.sourceURL,
            thumbnailData: thumbnailData
        )
        return try? storePayload(from: template, archiveData: archiveData, document: document, listing: listing)
    }

    private static func storePayload(
        from payload: ImportPayload,
        archiveData: Data,
        document: WebPageArchiveDocument,
        listing: StoreListing
    ) throws -> (payload: ImportPayload, document: WebPageArchiveDocument) {
        var document = document
        document.store = listing
        var payload = payload
        payload.data = try repack(archiveData, with: document)
        payload.originalName = "\(WebPageArchiveService.slug(for: listing.itemName)).\(fileExtension)"
        payload.contentType = .contextStore
        payload.displayTitle = listing.itemName
        payload.displaySubtitle = subtitle(for: listing)
        return (payload, document)
    }

    static func subtitle(for listing: StoreListing) -> String {
        [listing.brand, priceText(listing), listing.storeName].compactMap { $0 }.joined(separator: " · ")
    }

    static func priceText(_ listing: StoreListing) -> String? {
        formattedPrice(listing.price, currency: listing.currency)
    }

    static func originalPriceText(_ listing: StoreListing) -> String? {
        listing.isOnSale ? formattedPrice(listing.originalPrice, currency: listing.currency) : nil
    }

    static func formattedPrice(_ price: String?, currency: String?) -> String? {
        guard let price else { return nil }
        guard let number = Double(price) else { return price }
        return number.formatted(.currency(code: currency ?? "USD"))
    }

    /// Search text for a listing, so "black wool overshirt size 48" finds it.
    static func searchableText(for listing: StoreListing) -> String {
        var parts = [listing.brand, listing.itemName, listing.category, listing.material, listing.condition, listing.storeName, listing.seller]
        parts += (listing.colors ?? []).map(Optional.some)
        if let sizes = listing.sizes, !sizes.isEmpty { parts.append("Sizes " + sizes.joined(separator: " ")) }
        if let size = listing.size { parts.append("Size " + size) }
        parts.append(priceText(listing))
        return parts.compactMap { $0 }.joined(separator: " · ")
    }

    /// Builds the listing from the page's structured product data first, then
    /// lets the on-device model fill gaps. A page with a named, priced product
    /// is a listing whether or not Apple Intelligence is available.
    static func structuredListing(from document: WebPageArchiveDocument, url: URL) -> StoreListing {
        let product = document.product
        return StoreListing(
            itemName: product?.name ?? document.title,
            brand: product?.brand,
            category: product?.category,
            price: product?.price,
            currency: product?.currency,
            storeName: document.siteName ?? WebPageArchiveService.displayHost(for: url),
            summary: document.summary,
            originalPrice: product?.originalPrice,
            availability: product?.availability,
            sizes: product?.sizes,
            soldOutSizes: product?.soldOutSizes,
            colors: product?.colors,
            material: product?.material,
            sku: product?.sku,
            rating: product?.ratingValue,
            ratingCount: product?.ratingCount
        )
    }

    static func hasStructuredListing(_ document: WebPageArchiveDocument) -> Bool {
        document.product?.name != nil && document.product?.price != nil
    }

    private static func screen(_ document: WebPageArchiveDocument, url: URL) async -> StoreListing? {
        var listing = structuredListing(from: document, url: url)
        let structured = hasStructuredListing(document)
        guard SystemLanguageModel.default.isAvailable else { return structured ? listing : nil }
        let product = document.product
        let evidence = """
            URL: \(url.host ?? "")\(url.path)
            Site: \(listing.storeName ?? "")
            Title: \(document.title)
            Description: \(document.summary ?? "")
            Structured product: name=\(product?.name ?? "") brand=\(product?.brand ?? "") price=\(product?.price ?? "") currency=\(product?.currency ?? "") availability=\(product?.availability ?? "") sizes=\((product?.sizes ?? []).joined(separator: ", ")) colors=\((product?.colors ?? []).joined(separator: ", "))
            Page text: \(document.paragraphs.joined(separator: " | ").prefix(1_500))
            """
        let session = LanguageModelSession(instructions: """
            You screen saved web links. Decide whether the page is a shopping listing for a specific item, then extract details. Use only the supplied evidence and never invent facts.
            """)
        guard let screening = try? await session.respond(to: evidence, generating: StoreScreening.self).content else {
            return structured ? listing : nil
        }
        guard screening.isStoreListing || structured else { return nil }
        func clean(_ value: String) -> String? {
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        func cleanList(_ values: [String]) -> [String]? {
            var seen = Set<String>()
            let cleaned = values.compactMap(clean).filter { $0.count <= 40 && seen.insert($0.lowercased()).inserted }
            return cleaned.isEmpty ? nil : cleaned
        }
        // Structured data wins wherever the page provided it; the model only
        // fills fields the shop left out.
        if product?.name == nil { listing.itemName = clean(screening.itemName) ?? listing.itemName }
        listing.brand = listing.brand ?? clean(screening.brand)
        listing.category = listing.category ?? clean(screening.category)
        listing.condition = clean(screening.condition)
        listing.size = clean(screening.size)
        listing.sizes = listing.sizes ?? cleanList(screening.sizes)
        listing.colors = listing.colors ?? cleanList(screening.colors)
        if listing.price == nil, let price = clean(screening.price), Double(price) != nil,
           document.paragraphs.joined(separator: " ").contains(price) || (document.summary ?? "").contains(price) {
            listing.price = price
        }
        listing.summary = clean(screening.summary) ?? listing.summary
        return listing
    }

    private static func repack(_ data: Data, with document: WebPageArchiveDocument) throws -> Data {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ContextStoreArchives", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let contentRoot = root.appendingPathComponent("contents", isDirectory: true)
        let sourceURL = root.appendingPathComponent("source.zip")
        let outputURL = root.appendingPathComponent("store.\(fileExtension)")
        try FileManager.default.createDirectory(at: contentRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try data.write(to: sourceURL)
        let source = try Archive(url: sourceURL, accessMode: .read)
        var paths: [String] = []
        for entry in source where entry.type == .file && entry.path != WebPageArchiveService.manifestPath {
            let destination = contentRoot.appendingPathComponent(entry.path)
            try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            _ = try source.extract(entry, to: destination)
            paths.append(entry.path)
        }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(document).write(
            to: contentRoot.appendingPathComponent(WebPageArchiveService.manifestPath),
            options: [.atomic, .completeFileProtection]
        )
        let output = try Archive(url: outputURL, accessMode: .create)
        for path in [WebPageArchiveService.manifestPath] + paths {
            try output.addEntry(with: path, relativeTo: contentRoot)
        }
        return try Data(contentsOf: outputURL)
    }
}
