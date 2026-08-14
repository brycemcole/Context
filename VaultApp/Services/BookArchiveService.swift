import Foundation
import ZIPFoundation

enum BookArchiveService {
    private static let imageExtensions = Set(["jpg", "jpeg", "png", "webp", "gif", "heic", "avif"])

    struct ComicInspection {
        var metadata: BookImportMetadata
        var pagePaths: [String]
        var coverPageIndex: Int?
    }

    struct EPUBBook {
        var title: String?
        var author: String?
        var rootDirectory: URL
        var chapters: [URL]
    }

    static func inspectComic(at url: URL) throws -> ComicInspection {
        let archive = try Archive(url: url, accessMode: .read)
        let pages = archive.compactMap { entry -> String? in
            guard entry.type == .file,
                  !(entry.path as NSString).lastPathComponent.hasPrefix("."),
                  imageExtensions.contains(URL(fileURLWithPath: entry.path).pathExtension.lowercased()) else { return nil }
            return entry.path
        }.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        guard !pages.isEmpty else { throw VaultError.unreadableFile(url) }

        let comicInfo = archive.first { $0.path.lowercased().hasSuffix("comicinfo.xml") }
            .flatMap { entry -> ComicInfoValues? in
                var data = Data()
                guard (try? archive.extract(entry, consumer: { data.append($0) })) != nil else { return nil }
                return ComicInfoParser.parse(data)
            }
        let fallback = parseFileName(url.deletingPathExtension().lastPathComponent)
        return ComicInspection(
            metadata: BookImportMetadata(
                series: normalizedSeriesTitle(comicInfo?.series?.nilIfEmpty ?? fallback.series),
                title: comicInfo?.title?.nilIfEmpty,
                author: comicInfo?.writer?.nilIfEmpty,
                summary: comicInfo?.summary?.nilIfEmpty,
                volume: comicInfo?.volume.flatMap(Double.init) ?? fallback.volume,
                chapter: comicInfo?.number.flatMap(Double.init) ?? fallback.chapter,
                pageCount: pages.count
            ),
            pagePaths: pages,
            coverPageIndex: comicInfo?.coverPageIndex
        )
    }

    static func normalizedSeriesTitle(_ raw: String) -> String {
        var value = raw.replacingOccurrences(of: "_", with: " ")
        // Some exporters append the chapter number to ComicInfo's Series field
        // (for example, “Jujutsu Kaisen Modulo 24”). Keep that number as chapter
        // metadata, not as part of the shelf title.
        value = value.replacingOccurrences(
            of: #"(?i)\s*(?:[-–—:]\s*)?(?:(?:chapter|ch|volume|vol)\.?\s*)?\d+(?:\.\d+)?\s*$"#,
            with: "",
            options: .regularExpression
        )
        value = value.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        return value.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
    }

    static func comicPagePaths(at url: URL) throws -> [String] {
        try inspectComic(at: url).pagePaths
    }

    static func comicCoverPagePath(at url: URL) throws -> String? {
        let inspection = try inspectComic(at: url)
        guard let index = inspection.coverPageIndex,
              inspection.pagePaths.indices.contains(index) else { return inspection.pagePaths.first }
        return inspection.pagePaths[index]
    }

    static func extractComicPage(at path: String, from archiveURL: URL) throws -> Data {
        let archive = try Archive(url: archiveURL, accessMode: .read)
        guard let entry = archive[path] else { throw VaultError.unreadableFile(archiveURL) }
        var data = Data()
        _ = try archive.extract(entry, consumer: { data.append($0) })
        return data
    }

    /// Streams a page directly from the archive to disk. The reader uses this
    /// path so a compressed page is not copied through a growing Data buffer and
    /// then copied again during an atomic write.
    static func extractComicPage(at path: String, from archiveURL: URL, to destinationURL: URL) throws {
        let archive = try Archive(url: archiveURL, accessMode: .read)
        guard let entry = archive[path] else { throw VaultError.unreadableFile(archiveURL) }
        try? FileManager.default.removeItem(at: destinationURL)
        _ = try archive.extract(entry, to: destinationURL)
    }

    static func prepareEPUB(at url: URL, identifier: UUID) throws -> EPUBBook {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("VaultBooks", isDirectory: true)
            .appendingPathComponent(identifier.uuidString, isDirectory: true)
        try? FileManager.default.removeItem(at: root)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.unzipItem(at: url, to: root)

        let containerURL = root.appendingPathComponent("META-INF/container.xml")
        let container = try ContainerParser.parse(Data(contentsOf: containerURL))
        let opfURL = root.appendingPathComponent(container)
        let package = try PackageParser.parse(Data(contentsOf: opfURL))
        let base = opfURL.deletingLastPathComponent()
        let chapters = package.spine.compactMap { package.manifest[$0] }.map { base.appendingPathComponent($0) }
        guard !chapters.isEmpty else { throw VaultError.unreadableFile(url) }
        return EPUBBook(title: package.title, author: package.author, rootDirectory: root, chapters: chapters)
    }

    private static func parseFileName(_ name: String) -> (series: String, volume: Double?, chapter: Double?) {
        let volume = firstNumber(in: name, pattern: #"(?i)(?:vol(?:ume)?\.?|v)\s*([0-9]+(?:\.[0-9]+)?)"#)
        let chapter = firstNumber(in: name, pattern: #"(?i)(?:ch(?:apter)?\.?|c)\s*([0-9]+(?:\.[0-9]+)?)"#)
        var series = name
        for pattern in [#"(?i)\s*[-_\[]?\s*(?:vol(?:ume)?\.?|v)\s*[0-9]+(?:\.[0-9]+)?.*$"#, #"(?i)\s*[-_\[]?\s*(?:ch(?:apter)?\.?|c)\s*[0-9]+(?:\.[0-9]+)?.*$"#] {
            series = series.replacingOccurrences(of: pattern, with: "", options: .regularExpression)
        }
        series = series.replacingOccurrences(of: "_", with: " ").trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
        return (normalizedSeriesTitle(series.isEmpty ? name : series), volume, chapter)
    }

    private static func firstNumber(in string: String, pattern: String) -> Double? {
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: string, range: NSRange(string.startIndex..., in: string)),
              let range = Range(match.range(at: 1), in: string) else { return nil }
        return Double(string[range])
    }
}

private struct ComicInfoValues {
    var series: String?
    var title: String?
    var writer: String?
    var summary: String?
    var volume: String?
    var number: String?
    var coverPageIndex: Int?
}

private final class ComicInfoParser: NSObject, XMLParserDelegate {
    private var element = ""
    private var text = ""
    private var values = ComicInfoValues()

    static func parse(_ data: Data) -> ComicInfoValues? {
        let delegate = ComicInfoParser()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        return parser.parse() ? delegate.values : nil
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        element = elementName.lowercased(); text = ""
        if element == "page",
           attributeDict["Type"]?.caseInsensitiveCompare("FrontCover") == .orderedSame,
           let image = attributeDict["Image"].flatMap(Int.init) {
            values.coverPageIndex = image
        }
    }
    func parser(_ parser: XMLParser, foundCharacters string: String) { text += string }
    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        switch elementName.lowercased() {
        case "series": values.series = value
        case "title": values.title = value
        case "writer": values.writer = value
        case "summary": values.summary = value
        case "volume": values.volume = value
        case "number": values.number = value
        default: break
        }
    }
}

private final class ContainerParser: NSObject, XMLParserDelegate {
    private var path: String?
    static func parse(_ data: Data) throws -> String {
        let delegate = ContainerParser(); let parser = XMLParser(data: data); parser.delegate = delegate
        guard parser.parse(), let path = delegate.path else { throw VaultError.invalidVaultConfig }
        return path
    }
    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        if elementName.lowercased().hasSuffix("rootfile") { path = attributeDict["full-path"] }
    }
}

private final class PackageParser: NSObject, XMLParserDelegate {
    var manifest: [String: String] = [:]
    var spine: [String] = []
    var title: String?
    var author: String?
    private var currentElement = ""
    private var text = ""

    static func parse(_ data: Data) throws -> PackageParser {
        let delegate = PackageParser(); let parser = XMLParser(data: data); parser.delegate = delegate
        guard parser.parse() else { throw VaultError.invalidVaultConfig }
        return delegate
    }
    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        currentElement = elementName.split(separator: ":").last.map(String.init)?.lowercased() ?? elementName.lowercased(); text = ""
        if currentElement == "item", let id = attributeDict["id"], let href = attributeDict["href"] { manifest[id] = href.removingPercentEncoding ?? href }
        if currentElement == "itemref", attributeDict["linear"] != "no", let id = attributeDict["idref"] { spine.append(id) }
    }
    func parser(_ parser: XMLParser, foundCharacters string: String) { text += string }
    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        let local = elementName.split(separator: ":").last.map(String.init)?.lowercased() ?? elementName.lowercased()
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if local == "title", title == nil { title = value }
        if local == "creator", author == nil { author = value }
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
