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

struct StoreListing: Codable, Equatable, Sendable {
    var itemName: String
    var brand: String?
    var category: String?
    var condition: String?
    var size: String?
    var price: String?
    var currency: String?
    var seller: String?
    var storeName: String?
    var summary: String?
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
    @Guide(description: "Size if stated. Empty when unknown.")
    var size: String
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

    static func convert(
        _ archived: (payload: ImportPayload, document: WebPageArchiveDocument)
    ) async -> (payload: ImportPayload, document: WebPageArchiveDocument)? {
        guard let url = URL(string: archived.document.sourceURL), !isBlockedHost(url),
              !ShareAttachmentPolicy.isArchivablePostURL(url),
              let listing = await screen(archived.document, url: url) else { return nil }
        var document = archived.document
        document.store = listing
        guard let data = try? repack(archived.payload.data, with: document) else { return nil }
        var payload = archived.payload
        payload.data = data
        payload.originalName = "\(WebPageArchiveService.slug(for: listing.itemName)).\(fileExtension)"
        payload.contentType = .contextStore
        payload.displayTitle = listing.itemName
        payload.displaySubtitle = [listing.brand, priceText(listing), listing.storeName]
            .compactMap { $0 }.joined(separator: " · ")
        return (payload, document)
    }

    static func priceText(_ listing: StoreListing) -> String? {
        guard let price = listing.price else { return nil }
        guard let number = Double(price) else { return price }
        return number.formatted(.currency(code: listing.currency ?? "USD"))
    }

    private static func screen(_ document: WebPageArchiveDocument, url: URL) async -> StoreListing? {
        let product = document.product
        let storeName = document.siteName ?? WebPageArchiveService.displayHost(for: url)
        var listing = StoreListing(
            itemName: product?.name ?? document.title,
            brand: product?.brand,
            price: product?.price,
            currency: product?.currency,
            storeName: storeName,
            summary: document.summary
        )
        guard SystemLanguageModel.default.isAvailable else {
            return product?.price != nil ? listing : nil
        }
        let evidence = """
            URL: \(url.host ?? "")\(url.path)
            Site: \(storeName)
            Title: \(document.title)
            Description: \(document.summary ?? "")
            Structured product: name=\(product?.name ?? "") brand=\(product?.brand ?? "") price=\(product?.price ?? "") currency=\(product?.currency ?? "") availability=\(product?.availability ?? "")
            Page text: \(document.paragraphs.joined(separator: " | ").prefix(1_500))
            """
        let session = LanguageModelSession(instructions: """
            You screen saved web links. Decide whether the page is a shopping listing for a specific item, then extract details. Use only the supplied evidence and never invent facts.
            """)
        guard let screening = try? await session.respond(to: evidence, generating: StoreScreening.self).content else {
            return product?.price != nil ? listing : nil
        }
        guard screening.isStoreListing else { return nil }
        func clean(_ value: String) -> String? {
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        listing.itemName = clean(screening.itemName) ?? listing.itemName
        listing.brand = clean(screening.brand) ?? listing.brand
        listing.category = clean(screening.category)
        listing.condition = clean(screening.condition)
        listing.size = clean(screening.size)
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
