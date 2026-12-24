import Foundation
import UIKit
import LinkPresentation
import WebKit
import UniformTypeIdentifiers
import ZIPFoundation

extension UTType {
    static let contextPage = UTType(
        exportedAs: "com.bryce.context.page",
        conformingTo: .archive
    )
}

struct WebPageArchiveDocument: Codable, Equatable, Sendable {
    var version: Int
    var title: String
    var byline: String?
    var siteName: String?
    var sourceURL: String
    var fetchedAt: Date
    var leadImagePath: String?
    var paragraphs: [String]
    var publishedAt: String? = nil
    var summary: String? = nil
    var blocks: [WebPageBlock]? = nil
    var product: WebPageProduct? = nil
}

struct LoadedWebPage: Sendable {
    let document: WebPageArchiveDocument
    let heroURL: URL?
    let extractionRoot: URL

    func removeExtractedFiles() {
        try? FileManager.default.removeItem(at: extractionRoot)
    }
}

/// Whole-page web archiving: fetches an article URL, extracts the readable
/// content with an on-device readability pass, and packs text plus the hero
/// image into an encrypted `contextpage` archive. The stored snapshot never
/// depends on the original site staying online.
enum WebPageArchiveService {
    static let fileExtension = "contextpage"
    static let documentVersion = 1
    static let manifestPath = "page.json"
    private static let leadImagePath = "lead.img"
    private static let maximumHTMLBytes = 5 * 1_024 * 1_024
    private static let maximumImageBytes = 8 * 1_024 * 1_024
    private static let maximumParagraphs = 600
    private static let minimumParagraphCharacters = 40
    private static let maximumSearchCharacters = 300_000

    private static let encoder: JSONEncoder = {
        let value = JSONEncoder()
        value.dateEncodingStrategy = .secondsSince1970
        value.outputFormatting = [.sortedKeys]
        return value
    }()

    private static let decoder: JSONDecoder = {
        let value = JSONDecoder()
        value.dateDecodingStrategy = .secondsSince1970
        return value
    }()

    static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 20
        configuration.timeoutIntervalForResource = 60
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        return URLSession(configuration: configuration)
    }()

    static let userAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 26_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Mobile/15E148 Safari/604.1"

    // MARK: Fetch and archive

    static func archive(url: URL, rich: Bool = false) async -> (payload: ImportPayload, document: WebPageArchiveDocument)? {
        guard url.scheme?.lowercased() == "http" || url.scheme?.lowercased() == "https" else { return nil }
        if rich, let page = await richArchive(url: url) { return page }
        guard !Task.isCancelled else { return nil }
        var request = URLRequest(url: url)
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        if let (data, response) = try? await session.data(for: request),
           let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
           data.count <= maximumHTMLBytes {
            let html = String(decoding: data, as: UTF8.self)
            if let archive = await archive(html: html, url: url, pageURL: response.url ?? url) { return archive }
        }
        guard !Task.isCancelled else { return nil }
        return await renderedArchive(url: url)
    }

    static func needsRenderedContent(title: String, paragraphs: [String]) -> Bool {
        let text = paragraphs.joined(separator: " ").lowercased()
        let title = title.lowercased()
        let markers = ["powered and protected by", "verify you are human", "verify that you are human", "checking your browser", "enable javascript and cookies", "access denied", "just a moment", "security verification", "please enable javascript", "please enable js", "captcha", "checking if the site connection is secure", "press & hold"]
        if text.trimmingCharacters(in: .whitespacesAndNewlines).count < 40 { return true }
        if markers.contains(where: { title.hasPrefix($0) }) { return true }
        return text.count < 1500 && markers.contains(where: { text.contains($0) })
    }

    static let renderedHTMLScript = #"""
    const root = document.querySelector('main, article, [role="main"]') || document.body;
    if (!root) return '';
    const escape = value => value.replaceAll('&', '&amp;').replaceAll('<', '&lt;').replaceAll('>', '&gt;');
    const lines = root.innerText.split(/\n+/).map(line => line.trim()).filter(Boolean);
    return '<html><head>' + document.head.innerHTML + '</head><body>' + lines.map(line => '<p>' + escape(line) + '</p>').join('') + '</body></html>';
    """#

    @MainActor
    private static func renderedArchive(url: URL) async -> (payload: ImportPayload, document: WebPageArchiveDocument)? {
        var configuration = WebPage.Configuration()
        configuration.websiteDataStore = .nonPersistent()
        let page = WebPage(configuration: configuration)
        defer { page.stopLoading() }
        var request = URLRequest(url: url)
        request.timeoutInterval = 20
        do {
            for try await _ in page.load(request) { try Task.checkCancellation() }
            for _ in 0..<12 {
                try Task.checkCancellation()
                if let html = try await page.callJavaScript(renderedHTMLScript) as? String,
                   !needsRenderedContent(title: extractTitle(from: html) ?? "", paragraphs: extractParagraphs(from: html)),
                   let archive = await archive(html: html, url: url, pageURL: page.url ?? url) {
                    return archive
                }
                try await Task.sleep(for: .seconds(1))
            }
        } catch {
            VaultPrivacyLog.failure("web page archive failed", error: error, category: "web-archive")
            return nil
        }
        return nil
    }

    static func archive(html: String, url: URL, pageURL: URL, preservedImage: Data? = nil) async -> (payload: ImportPayload, document: WebPageArchiveDocument)? {
        guard html.utf8.count <= maximumHTMLBytes else { return nil }
        let title = extractTitle(from: html) ?? url.host ?? "Archived Page"
        let byline = metaContent(in: html, keys: ["author", "article:author", "parsely-author"])
            .flatMap { value in value.hasPrefix("http") ? nil : value }
        let siteName = metaContent(in: html, keys: ["og:site_name"]) ?? displayHost(for: url)
        let paragraphs = extractParagraphs(from: html)
        guard !needsRenderedContent(title: title, paragraphs: paragraphs) else { return nil }
        let leadImageData: Data?
        if let preservedImage { leadImageData = preservedImage }
        else { leadImageData = await imageData(from: html, pageURL: pageURL) }

        let document = WebPageArchiveDocument(
            version: documentVersion,
            title: title,
            byline: byline,
            siteName: siteName,
            sourceURL: url.absoluteString,
            fetchedAt: Date(),
            leadImagePath: leadImageData == nil ? nil : leadImagePath,
            paragraphs: paragraphs
        )

        guard let archiveData = try? createArchiveData(document: document, leadImageData: leadImageData) else {
            return nil
        }
        var thumbnailData: Data?
        if let leadImageData, let image = UIImage(data: leadImageData) {
            thumbnailData = image.preparingThumbnail(of: CGSize(width: 640, height: 640))?
                .jpegData(compressionQuality: 0.82)
        }
        let payload = ImportPayload(
            data: archiveData,
            originalName: "\(slug(for: title)).\(fileExtension)",
            contentType: .contextPage,
            kind: .document,
            capturedAt: Date(),
            sourceURL: url.absoluteString,
            displayTitle: title,
            displaySubtitle: siteName,
            thumbnailData: thumbnailData
        )
        return (payload, document)
    }

    static func loadPage(at archiveURL: URL) throws -> LoadedWebPage {
        let archive = try Archive(url: archiveURL, accessMode: .read)
        guard let manifestEntry = archive[manifestPath], manifestEntry.type == .file else {
            throw CocoaError(.fileReadCorruptFile)
        }
        var manifestData = Data()
        _ = try archive.extract(manifestEntry) { chunk in
            manifestData.append(chunk)
        }
        let document = try decoder.decode(WebPageArchiveDocument.self, from: manifestData)
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ContextPagePreviews", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        var heroURL: URL?
        for entry in archive where entry.type == .file && entry.path.hasPrefix("img/") {
            let destination = root.appendingPathComponent(entry.path)
            try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            _ = try archive.extract(entry, to: destination)
        }
        if let leadPath = document.leadImagePath {
            let destination = root.appendingPathComponent(leadPath)
            if FileManager.default.fileExists(atPath: destination.path) { heroURL = destination }
        }
        if heroURL == nil, let leadPath = document.leadImagePath, let entry = archive[leadPath], entry.type == .file {
            let destination = root.appendingPathComponent(leadPath)
            _ = try archive.extract(entry, to: destination)
            heroURL = destination
        }
        return LoadedWebPage(document: document, heroURL: heroURL, extractionRoot: root)
    }

    /// Body text copied into `VaultEntry.ocrText` so full-text search finds
    /// archived articles without OCR.
    static func searchableText(for document: WebPageArchiveDocument) -> String? {
        let joined = document.paragraphs.joined(separator: " ")
        guard !joined.isEmpty else { return nil }
        return String(joined.prefix(maximumSearchCharacters))
    }

    private static func createArchiveData(document: WebPageArchiveDocument, leadImageData: Data?) throws -> Data {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ContextPageArchives", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let contentRoot = root.appendingPathComponent("contents", isDirectory: true)
        let archiveURL = root.appendingPathComponent("page.\(fileExtension)")
        try FileManager.default.createDirectory(at: contentRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        try encoder.encode(document).write(
            to: contentRoot.appendingPathComponent(manifestPath),
            options: [.atomic, .completeFileProtection]
        )
        if let leadImageData, document.leadImagePath != nil {
            try leadImageData.write(
                to: contentRoot.appendingPathComponent(leadImagePath),
                options: [.atomic, .completeFileProtection]
            )
        }
        let archive = try Archive(url: archiveURL, accessMode: .create)
        let paths = [manifestPath] + (leadImageData == nil ? [] : [leadImagePath])
        for path in paths {
            try archive.addEntry(with: path, relativeTo: contentRoot)
        }
        return try Data(contentsOf: archiveURL, options: [.mappedIfSafe])
    }

    private static func fetchImageData(from url: URL, pageURL: URL) async -> Data? {
        guard ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return nil }
        var request = URLRequest(url: url)
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue(pageURL.absoluteString, forHTTPHeaderField: "Referer")
        request.setValue("image/avif,image/webp,image/*;q=0.8", forHTTPHeaderField: "Accept")
        guard let (data, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse,
              http.statusCode == 200,
              data.count <= maximumImageBytes,
              let image = UIImage(data: data), image.size.width >= 80, image.size.height >= 80 else { return nil }
        return image.preparingThumbnail(of: CGSize(width: 1200, height: 1200))?.jpegData(compressionQuality: 0.85)
    }

    private static func absoluteURL(_ value: URL, against base: URL) -> URL {
        if value.scheme != nil { return value }
        return URL(string: value.absoluteString, relativeTo: base) ?? base
    }

    static func displayHost(for url: URL) -> String {
        (url.host ?? "Web Page").replacingOccurrences(of: "www.", with: "")
    }

    /// Filesystem-safe archive name derived from the title.
    static func slug(for title: String) -> String {
        let cleaned = title
            .map { character -> String in
                character.isLetter || character.isNumber ? String(character) : " "
            }
            .joined()
            .split(separator: " ")
            .joined(separator: "-")
            .lowercased()
        let trimmed = String(cleaned.prefix(60))
        return trimmed.isEmpty ? "archived-page" : trimmed
    }

    // MARK: Readability extraction (pure, unit-tested)

    /// Article title, falling back through the standard metadata hierarchy.
    static func extractTitle(from html: String) -> String? {
        if let value = metaContent(in: html, keys: ["og:title", "twitter:title"], decoded: true) {
            return value
        }
        if let tagged = firstTagContents(html, tag: "title") {
            let cleaned = decodeEntities(stripTags(tagged)).trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleaned.isEmpty { return cleaned }
        }
        if let heading = firstTagContents(html, tag: "h1") {
            let cleaned = decodeEntities(stripTags(heading)).trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleaned.isEmpty { return cleaned }
        }
        return nil
    }

    static func extractParagraphs(from html: String) -> [String] {
        var text = removeElement(withComments: html)
        for tag in ["head", "script", "style", "noscript", "nav", "header", "footer", "aside", "form", "svg", "iframe", "button", "select", "option"] {
            text = removeElement(named: tag, from: text)
        }
        text = text.replacingOccurrences(
            of: "</(p|div|h[1-6]|li|blockquote|section|article|tr|figure)>",
            with: "\n",
            options: [.regularExpression, .caseInsensitive]
        )
        text = text.replacingOccurrences(
            of: "<br\\s*/?>|</?p\\b[^>]*>",
            with: "\n",
            options: [.regularExpression, .caseInsensitive]
        )
        text = stripTags(text)
        text = decodeEntities(text)

        let lines = text.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        var candidates = lines.filter { $0.count >= minimumParagraphCharacters }
        if candidates.isEmpty {
            candidates = lines.filter { $0.count >= 12 }
            if let description = metaContent(in: html, keys: ["description", "og:description"]),
               description.count >= 12, !candidates.contains(description) {
                candidates.insert(description, at: 0)
            }
        }
        guard !candidates.isEmpty else { return [] }
        var collected: [String] = []
        var totalCharacters = 0
        for paragraph in candidates {
            collected.append(paragraph)
            totalCharacters += paragraph.count
            if collected.count >= maximumParagraphs || totalCharacters >= maximumSearchCharacters {
                break
            }
        }
        return collected
    }

    /// Content of `<meta property|name="key" ... content="value">` for any of
    /// `keys`, tolerant of attribute order.
    static func metaContent(in html: String, keys: [String], decoded: Bool = true) -> String? {
        let loweredKeys = Set(keys.map { $0.lowercased() })
        for tag in matchesGroups(of: "<meta\\b[^>]*>", in: html) {
            guard let key = attribute("property", in: tag) ?? attribute("name", in: tag),
                  loweredKeys.contains(key.lowercased()),
                  let content = attribute("content", in: tag) else { continue }
            let value = decoded ? decodeEntities(content) : content
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        return nil
    }

    static func attribute(_ name: String, in tag: String) -> String? {
        let pattern = #"(?:^|\s)"# + NSRegularExpression.escapedPattern(for: name) + #"\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s>]+))"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive, .dotMatchesLineSeparators]),
              let match = regex.firstMatch(in: tag, range: NSRange(tag.startIndex..., in: tag)) else { return nil }
        let source = tag as NSString
        for index in 1...3 where match.range(at: index).location != NSNotFound {
            return source.substring(with: match.range(at: index))
        }
        return nil
    }

    static func imageCandidates(in html: String, pageURL: URL) -> [URL] {
        var values: [String] = []
        for key in ["og:image:secure_url", "og:image", "og:image:url", "twitter:image", "twitter:image:src"] {
            for tag in matchesGroups(of: "<meta\\b[^>]*>", in: html) {
                if (attribute("property", in: tag) ?? attribute("name", in: tag))?.lowercased() == key,
                   let content = attribute("content", in: tag) { values.append(content) }
            }
        }
        for tag in matchesGroups(of: "<link\\b[^>]*>", in: html) {
            if attribute("rel", in: tag)?.lowercased() == "image_src", let href = attribute("href", in: tag) { values.append(href) }
        }
        for script in matchesGroups(of: "(?s)<script\\b[^>]*>.*?</script\\s*>", in: html) {
            guard attribute("type", in: script)?.lowercased() == "application/ld+json",
                  let content = firstTagContents(script, tag: "script"),
                  let data = content.data(using: .utf8), let json = try? JSONSerialization.jsonObject(with: data) else { continue }
            values += structuredImages(json)
        }
        let body = firstTagContents(html, tag: "main") ?? firstTagContents(html, tag: "article") ?? firstTagContents(html, tag: "body") ?? html
        for tag in matchesGroups(of: "<img\\b[^>]*>", in: body).prefix(20) {
            if let source = attribute("data-src", in: tag) ?? attribute("src", in: tag) { values.append(source) }
        }
        var seen = Set<String>()
        return values.compactMap { raw in
            guard let url = URL(string: decodeEntities(raw).trimmingCharacters(in: .whitespacesAndNewlines), relativeTo: pageURL)?.absoluteURL,
                  ["http", "https"].contains(url.scheme?.lowercased() ?? ""), url.host != nil,
                  seen.insert(url.absoluteString).inserted else { return nil }
            return url
        }
    }

    private static func structuredImages(_ value: Any) -> [String] {
        if let array = value as? [Any] { return array.flatMap { structuredImages($0) } }
        guard let object = value as? [String: Any] else { return [] }
        var result: [String] = []
        if let image = object["image"] as? String { result.append(image) }
        if let images = object["image"] as? [String] { result += images }
        if let image = object["image"] as? [String: Any], let url = image["url"] as? String ?? image["contentUrl"] as? String { result.append(url) }
        if let graph = object["@graph"] { result += structuredImages(graph) }
        return result
    }

    private static func imageData(from html: String, pageURL: URL) async -> Data? {
        for url in imageCandidates(in: html, pageURL: pageURL).prefix(6) {
            guard !Task.isCancelled else { return nil }
            if let data = await fetchImageData(from: url, pageURL: pageURL) { return data }
        }
        return await metadataImage(for: pageURL)
    }

    static func thumbnailData(for url: URL) async -> Data? {
        var request = URLRequest(url: url)
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        if let (data, response) = try? await session.data(for: request),
           let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode), data.count <= maximumHTMLBytes {
            return await imageData(from: String(decoding: data, as: UTF8.self), pageURL: response.url ?? url)
        }
        return await metadataImage(for: url)
    }

    @MainActor
    private static func metadataImage(for url: URL) async -> Data? {
        guard !Task.isCancelled else { return nil }
        let provider = LPMetadataProvider()
        provider.timeout = 12
        guard let metadata = try? await provider.startFetchingMetadata(for: url),
              let imageProvider = metadata.imageProvider,
              let type = imageProvider.registeredTypeIdentifiers.first(where: { UTType($0)?.conforms(to: .image) == true }) else { return nil }
        let data: Data? = try? await withCheckedThrowingContinuation { continuation in
            imageProvider.loadDataRepresentation(forTypeIdentifier: type) { data, error in
                if let error { continuation.resume(throwing: error) }
                else { continuation.resume(returning: data) }
            }
        }
        guard let data, data.count <= maximumImageBytes, let image = UIImage(data: data) else { return nil }
        return image.preparingThumbnail(of: CGSize(width: 1200, height: 1200))?.jpegData(compressionQuality: 0.85)
    }

    static func removeElement(named tag: String, from html: String) -> String {
        replacingMatches(
            of: "<\(tag)\\b[^>]*>.*?</\(tag)\\s*>|<\(tag)\\b[^>]*/>",
            in: html
        ) { _ in "" }
    }

    private static func removeElement(withComments html: String) -> String {
        replacingMatches(of: "<!--.*?-->", in: html) { _ in "" }
    }

    static func stripTags(_ html: String) -> String {
        replacingMatches(of: "<[^>]*>", in: html) { _ in "" }
    }

    private static func firstTagContents(_ html: String, tag: String) -> String? {
        firstGroup(of: "<\(tag)\\b[^>]*>(.*?)</\(tag)\\s*>", in: html, group: 1)
    }

    // MARK: HTML entity decoding

    private static let namedEntities: [String: String] = [
        "amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'", "nbsp": "\u{00A0}",
        "hellip": "\u{2026}", "mdash": "\u{2014}", "ndash": "\u{2013}",
        "rsquo": "\u{2019}", "lsquo": "\u{2018}", "rdquo": "\u{201D}", "ldquo": "\u{201C}",
        "copy": "\u{00A9}", "reg": "\u{00AE}", "trade": "\u{2122}", "deg": "\u{00B0}",
        "eacute": "\u{00E9}", "egrave": "\u{00E8}", "agrave": "\u{00E0}", "ccedil": "\u{00E7}",
        "uuml": "\u{00FC}", "ouml": "\u{00F6}", "auml": "\u{00E4}", "szlig": "\u{00DF}",
        "bullet": "\u{2022}", "middot": "\u{00B7}", "prime": "\u{2032}", "euro": "\u{20AC}",
        "pound": "\u{00A3}", "yen": "\u{00A5}", "times": "\u{00D7}", "divide": "\u{00F7}"
    ]

    static func decodeEntities(_ value: String) -> String {
        var text = replacingMatches(of: "&#x([0-9a-fA-F]+);", in: value) { token in
            scalar(from: UInt32(token.dropFirst(3).dropLast(), radix: 16))
        }
        text = replacingMatches(of: "&#(\\d+);", in: text) { token in
            scalar(from: UInt32(token.dropFirst(2).dropLast()))
        }
        text = replacingMatches(of: "&([a-zA-Z][a-zA-Z0-9]*);", in: text) { token in
            namedEntities[String(token.dropFirst().dropLast())]
        }
        return text
    }

    private static func scalar(from raw: UInt32?) -> String? {
        guard let raw, let scalar = Unicode.Scalar(raw) else { return nil }
        return String(Character(scalar))
    }

    // MARK: Regex helpers

    private static func matchesGroups(of pattern: String, in text: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return [] }
        let ns = text as NSString
        return regex.matches(in: text, options: [], range: NSRange(location: 0, length: ns.length))
            .map { ns.substring(with: $0.range) }
    }

    private static func firstGroup(of pattern: String, in text: String, group: Int) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive, .dotMatchesLineSeparators]) else { return nil }
        let ns = text as NSString
        guard let match = regex.firstMatch(in: text, options: [], range: NSRange(location: 0, length: ns.length)),
              group < match.numberOfRanges else { return nil }
        return ns.substring(with: match.range(at: group))
    }

    private static func replacingMatches(of pattern: String, in text: String, transform: (String) -> String?) -> String {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive, .dotMatchesLineSeparators]) else { return text }
        let ns = text as NSString
        let result = NSMutableString()
        var location = 0
        while location <= ns.length,
              let match = regex.firstMatch(
                in: text,
                options: [],
                range: NSRange(location: location, length: ns.length - location)
              ) {
            guard match.range.length > 0 else { break }
            if match.range.location > location {
                result.append(ns.substring(with: NSRange(location: location, length: match.range.location - location)))
            }
            let token = ns.substring(with: match.range)
            result.append(transform(token) ?? token)
            location = match.range.location + match.range.length
        }
        if location < ns.length {
            result.append(ns.substring(from: location))
        }
        return result as String
    }
}

struct LinkeeperBookmark: Sendable, Equatable {
    let title: String
    let url: URL
    let savedAt: Date?
    var category: String?
}

/// Where one exported category should land. Export files group links under
/// Markdown headings, and those groupings are usually worth keeping.
enum LinkeeperFolderAssignment: Sendable, Equatable {
    case importRoot
    case newFolder(name: String)
    case existing(id: UUID)
}

enum SavedLinkIdentity {
    static func isCandidate(_ entry: VaultEntry) -> Bool {
        entry.deletedAt == nil && !entry.ephemeralDuplicate &&
            (entry.kind == .link || entry.isWebPageArchive)
    }

    static func key(for entry: VaultEntry) -> String? {
        isCandidate(entry) ? webKey(entry.sourceURL) : nil
    }

    static func webKey(_ source: String?) -> String? {
        guard let source, let url = URL(string: source), url.host != nil,
              ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return nil }
        return key(for: url)
    }

    static func key(for url: URL) -> String {
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url.absoluteString }
        parts.scheme = parts.scheme?.lowercased()
        parts.host = parts.host?.lowercased()
        if (parts.scheme == "https" && parts.port == 443) || (parts.scheme == "http" && parts.port == 80) { parts.port = nil }
        // Keep hash routes and variant selectors, but ignore ordinary page anchors.
        if let fragment = parts.fragment, !fragment.contains("="), !fragment.hasPrefix("/") {
            parts.fragment = nil
        }
        if parts.path.isEmpty { parts.path = "/" }
        let weidian = ProductCurrency.isWeidian(url) && parts.path == "/item.html" &&
            parts.queryItems?.contains { $0.name == "itemID" && $0.value?.isEmpty == false } == true
        if weidian { parts.host = "weidian.com" }
        let tracking = Set(["fbclid", "gclid", "dclid", "msclkid", "igshid", "mc_cid", "mc_eid"])
        let items = parts.queryItems?.filter {
            !(weidian && $0.name.lowercased() == "spider_token") && !$0.name.lowercased().hasPrefix("utm_") && !tracking.contains($0.name.lowercased())
        }
        // Swift's stable sort preserves the order of repeated parameters.
        parts.queryItems = items?.isEmpty == false ? items?.sorted { $0.name < $1.name } : nil
        return parts.string ?? url.absoluteString
    }
}

enum LinkeeperImport {
    struct Result: Sendable {
        var bookmarks: [LinkeeperBookmark] = []
        var skipped = 0
        /// Headings in the order they appear, so the mapping UI can list them
        /// the way the file does.
        var categories: [String] = []
    }

    static func identity(for url: URL) -> String {
        SavedLinkIdentity.key(for: url)
    }

    static func parse(_ text: String) throws -> Result {
        let pattern = try NSRegularExpression(pattern: #"^(.*?)\s*-\s*\[(.*)\]\((.*)\)\s*(?:-\s*❤️)?$"#)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "M/d/yyyy, h:mm:ss a"
        var result = Result()
        var seen = Set<String>()
        var category: String?
        // A saved caption can contain newlines, which splits one bookmark
        // across several lines. Hold an unclosed link open until its closing
        // "](url)" arrives rather than discarding the whole entry.
        var pending: String?

        func bookmark(from line: String) -> LinkeeperBookmark? {
            let source = line as NSString
            guard let match = pattern.firstMatch(in: line, range: NSRange(location: 0, length: source.length)) else {
                return nil
            }
            let address = source.substring(with: match.range(at: 3))
            guard let url = URL(string: address),
                  ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
                  url.host != nil, url.user == nil, url.password == nil,
                  seen.insert(identity(for: url)).inserted else {
                return nil
            }
            let date = source.substring(with: match.range(at: 1))
                .replacingOccurrences(of: "\u{202F}", with: " ")
                .replacingOccurrences(of: "\u{00A0}", with: " ")
            let title = source.substring(with: match.range(at: 2)).trimmingCharacters(in: .whitespaces)
            return LinkeeperBookmark(
                title: title.isEmpty ? url.host ?? "Saved Link" : title,
                url: url,
                savedAt: formatter.date(from: date),
                category: category
            )
        }

        func append(_ found: LinkeeperBookmark) {
            if let category, !result.categories.contains(category) { result.categories.append(category) }
            result.bookmarks.append(found)
        }

        for rawLine in text.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if let open = pending {
                // Exporters wrap a caption's own newlines as blank lines, so a
                // gap inside an unclosed link is not the end of that bookmark.
                if line.isEmpty { continue }
                let continues = !line.hasPrefix("#") && open.count + line.count <= 4_000
                if continues, let found = bookmark(from: open + " " + line) {
                    pending = nil
                    append(found)
                    continue
                }
                if continues, !line.contains("](") {
                    pending = open + " " + line
                    continue
                }
                result.skipped += 1
                pending = nil
            }
            guard !line.isEmpty else { continue }
            if line.hasPrefix("#") {
                let heading = line.drop(while: { $0 == "#" }).trimmingCharacters(in: .whitespaces)
                category = heading.isEmpty ? nil : heading
                continue
            }
            if let found = bookmark(from: line) {
                append(found)
            } else if line.contains("[") && !line.contains("](") {
                // A caption with a newline in it splits one bookmark across
                // several lines; hold the opening line until its "](url)" lands.
                pending = line
            } else {
                result.skipped += 1
            }
        }
        if pending != nil { result.skipped += 1 }
        return result
    }
}
