import Foundation
import UIKit
import WebKit
import ZIPFoundation

struct WebPageBlock: Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable {
        case heading, paragraph, quote, list, orderedList, code, table, image, embed, rule
    }
    var kind: Kind
    var text: String?
    var markdown: String?
    var level: Int?
    var items: [String]?
    var rows: [[String]]?
    var headerRow: Bool?
    var imagePath: String?
    var alt: String?
    var caption: String?
    var language: String?
    var url: String?
    var width: Int?
    var height: Int?
    var displayWidth: Int?
}

enum ProductCurrency {
    private static let codes = Set(Locale.Currency.isoCurrencies.map(\.identifier))

    static func resolve(_ raw: String?, source: URL?) -> String? {
        let code = raw?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        // Older captures guessed USD for bare prices and JPY for every yen sign.
        if isWeidian(source), code == nil || code == "USD" || code == "JPY" { return "CNY" }
        if let code, codes.contains(code) { return code }
        if isMarksAndWeb(source) { return "JPY" }
        return nil
    }

    nonisolated static func isWeidian(_ url: URL?) -> Bool {
        guard let host = url?.host?.lowercased() else { return false }
        return host == "weidian.com" || host.hasSuffix(".weidian.com")
    }

    nonisolated static func isMarksAndWeb(_ url: URL?) -> Bool {
        guard let host = url?.host?.lowercased() else { return false }
        return host == "marksandweb.com" || host.hasSuffix(".marksandweb.com")
    }
}

struct WebPageProduct: Codable, Equatable, Sendable {
    var name: String?
    var brand: String?
    var price: String?
    var highPrice: String?
    var currency: String?
    var availability: String?
    var sku: String?
    var ratingValue: String?
    var ratingCount: String?
    var colors: [String]? = nil
    var sizes: [String]? = nil
    var selectedColor: String? = nil
    var variantTitle: String? = nil
}

private final class CaptureNavigator: NSObject, WKNavigationDelegate {
    private var continuation: CheckedContinuation<Void, Never>?
    func wait() async {
        await withCheckedContinuation { continuation = $0 }
    }
    private func finish() {
        continuation?.resume()
        continuation = nil
    }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { finish() }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { finish() }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { finish() }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { finish() }
}

extension WebPageArchiveService {
    private static let maximumRichImages = 120
    private static let maximumRichImageBytes = 90 * 1_024 * 1_024
    private static let richProbeScript = "return JSON.stringify([document.title || '', (document.body && document.body.innerText || '').slice(0, 1500), (document.body && document.body.innerText || '').length]);"

    /// Renders the page in a hidden WebKit view so scripts run, scrolls it to
    /// trigger lazy images, and returns the extractor's JSON.
    @MainActor
    static func renderedCapture(url: URL) async -> (json: String, snapshots: [Int: Data])? {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.defaultWebpagePreferences.preferredContentMode = .mobile
        let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 430, height: 932), configuration: configuration)
        webView.customUserAgent = userAgent
        webView.alpha = 1
        webView.isUserInteractionEnabled = false
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        let window = scene?.windows.first(where: \.isKeyWindow) ?? scene?.windows.first
        window?.insertSubview(webView, at: 0)
        let navigator = CaptureNavigator()
        webView.navigationDelegate = navigator
        defer {
            webView.stopLoading()
            webView.navigationDelegate = nil
            webView.removeFromSuperview()
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 25
        webView.load(request)
        let timeout = Task { try? await Task.sleep(for: .seconds(30)); webView.stopLoading() }
        await navigator.wait()
        timeout.cancel()
        guard !Task.isCancelled else { return nil }

        for attempt in 0..<14 {
            if let probe = try? await webView.callAsyncJavaScript(richProbeScript, contentWorld: .page) as? String,
               let data = probe.data(using: .utf8),
               let parts = try? JSONSerialization.jsonObject(with: data) as? [Any],
               parts.count == 3 {
                let title = parts[0] as? String ?? ""
                let text = parts[1] as? String ?? ""
                let length = (parts[2] as? Int) ?? text.count
                let blocked = needsRenderedContent(title: title, paragraphs: [text]) && length < 1_500
                if !blocked && (length > 400 || attempt >= 3) { break }
            }
            try? await Task.sleep(for: .seconds(2))
            if Task.isCancelled { return nil }
        }
        try? await Task.sleep(for: .seconds(1))
        guard let json = try? await webView.callAsyncJavaScript(richCaptureScript, arguments: ["sharedURL": url.absoluteString], contentWorld: .page) as? String else { return nil }
        return (json, await snapshots(in: json, webView: webView))
    }

    /// Diagrams and charts are often SVG or canvas with HTML labels layered on
    /// top. A WebKit snapshot of their region keeps exactly what the page shows.
    @MainActor
    private static func snapshots(in json: String, webView: WKWebView) async -> [Int: Data] {
        guard let data = json.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let blocks = root["blocks"] as? [[String: Any]] else { return [:] }
        var result: [Int: Data] = [:]
        let viewport = webView.bounds
        let deadline = Date().addingTimeInterval(30)
        for block in blocks {
            guard !Task.isCancelled, Date() < deadline, result.count < 16, let index = block["s"] as? Int,
                  let x = (block["sx"] as? NSNumber)?.doubleValue, let y = (block["sy"] as? NSNumber)?.doubleValue,
                  let width = (block["sw"] as? NSNumber)?.doubleValue, let height = (block["sh"] as? NSNumber)?.doubleValue,
                  width >= 40, height >= 40 else { continue }
            _ = try? await webView.callAsyncJavaScript("window.scrollTo(0, \(max(0, y - max(12, (viewport.height - height) / 2))));", contentWorld: .page)
            try? await Task.sleep(for: .milliseconds(800))
            let scrollY = (try? await webView.callAsyncJavaScript("return window.scrollY;", contentWorld: .page) as? NSNumber)?.doubleValue ?? 0
            let scrollX = (try? await webView.callAsyncJavaScript("return window.scrollX;", contentWorld: .page) as? NSNumber)?.doubleValue ?? 0
            let rect = CGRect(x: max(0, x - scrollX), y: y - scrollY, width: width, height: min(height, viewport.height))
                .intersection(viewport)
            guard rect.width >= 40, rect.height >= 40 else { continue }
            let configuration = WKSnapshotConfiguration()
            configuration.rect = rect
            configuration.snapshotWidth = NSNumber(value: min(rect.width * 3, 1_600))
            if let image = try? await webView.takeSnapshot(configuration: configuration), let png = image.pngData() {
                result[index] = png
            }
        }
        return result
    }

    private final class OnceResume<T: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<T?, Never>?
        init(_ continuation: CheckedContinuation<T?, Never>) { self.continuation = continuation }
        func resume(_ value: T?) {
            lock.lock(); let pending = continuation; continuation = nil; lock.unlock()
            pending?.resume(returning: value)
        }
    }

    /// Returns nil when `operation` has not finished within `seconds`, and
    /// cancels it so a stuck page cannot hold the caller indefinitely.
    static func withTimeout<T: Sendable>(seconds: Double, _ operation: @escaping @Sendable () async -> T?) async -> T? {
        await withCheckedContinuation { continuation in
            let once = OnceResume<T>(continuation)
            let work = Task { once.resume(await operation()) }
            Task {
                try? await Task.sleep(for: .seconds(seconds))
                once.resume(nil)
                work.cancel()
            }
        }
    }

    static func richArchive(url: URL) async -> (payload: ImportPayload, document: WebPageArchiveDocument)? {
        guard let capture = await withTimeout(seconds: 75, { await renderedCaptureBox(url: url) })?.value,
              let data = capture.json.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return await buildRichArchive(from: root, url: url, snapshots: capture.snapshots)
    }

    private struct CaptureBox: @unchecked Sendable { let value: (json: String, snapshots: [Int: Data]) }

    private static func renderedCaptureBox(url: URL) async -> CaptureBox? {
        await renderedCapture(url: url).map(CaptureBox.init)
    }

    private static func stringValue(_ value: Any?) -> String? {
        if let string = value as? String { return string.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty }
        if let number = value as? NSNumber { return number.stringValue }
        return nil
    }

    static func imageKey(_ raw: String) -> String {
        if raw.hasPrefix("data:") { return String(raw.prefix(120)) + "\(raw.count)" }
        var value = raw.split(separator: "?", maxSplits: 1).first.map(String.init) ?? raw
        value = value.replacingOccurrences(of: "_(\\d+x\\d*|x\\d+)(?=\\.\\w+$)", with: "", options: .regularExpression)
        value = value.replacingOccurrences(of: "-\\d+x\\d+(?=\\.\\w+$)", with: "", options: .regularExpression)
        return value
    }

    static func blocks(from raw: [[String: Any]]) -> [WebPageBlock] {
        raw.compactMap { item -> WebPageBlock? in
            guard let type = item["t"] as? String else { return nil }
            let text = stringValue(item["x"])
            switch type {
            case "h":
                guard let text else { return nil }
                return WebPageBlock(kind: .heading, text: text, level: item["l"] as? Int ?? 2)
            case "p":
                guard let text else { return nil }
                return WebPageBlock(kind: .paragraph, text: text, markdown: stringValue(item["m"]))
            case "q":
                guard let text else { return nil }
                return WebPageBlock(kind: .quote, text: text, markdown: stringValue(item["m"]))
            case "ul", "ol":
                guard let items = (item["i"] as? [String])?.filter({ !$0.isEmpty }), !items.isEmpty else { return nil }
                return WebPageBlock(kind: type == "ol" ? .orderedList : .list, items: items)
            case "code":
                guard let text else { return nil }
                return WebPageBlock(kind: .code, text: text, language: stringValue(item["lang"]))
            case "table":
                guard let rows = item["r"] as? [[String]], !rows.isEmpty else { return nil }
                return WebPageBlock(kind: .table, rows: rows, headerRow: item["th"] as? Bool)
            case "img":
                guard let source = stringValue(item["u"]) ?? (item["s"] as? Int).map({ "snap:\($0)" }) else { return nil }
                return WebPageBlock(kind: .image, alt: stringValue(item["a"]), caption: stringValue(item["c"]), url: source,
                                    width: item["iw"] as? Int, height: item["ih"] as? Int,
                                    displayWidth: (item["dw"] as? NSNumber)?.intValue)
            case "embed":
                guard let source = stringValue(item["u"]) else { return nil }
                return WebPageBlock(kind: .embed, text: text, url: source)
            case "hr":
                return WebPageBlock(kind: .rule)
            default:
                return nil
            }
        }
    }

    static func plainText(of blocks: [WebPageBlock], product: WebPageProduct?) -> [String] {
        var lines: [String] = []
        if let name = product?.name { lines.append(name) }
        for block in blocks {
            switch block.kind {
            case .heading, .paragraph, .quote, .code: if let text = block.text { lines.append(text) }
            case .list, .orderedList: lines += block.items ?? []
            case .table: lines += (block.rows ?? []).map { $0.joined(separator: " | ") }
            case .image: if let caption = block.caption { lines.append(caption) } else if let alt = block.alt { lines.append(alt) }
            case .embed, .rule: break
            }
        }
        return lines
    }

    private static func buildRichArchive(from root: [String: Any], url: URL, snapshots: [Int: Data]) async -> (payload: ImportPayload, document: WebPageArchiveDocument)? {
        var blocks = blocks(from: (root["blocks"] as? [[String: Any]]) ?? [])
        var product: WebPageProduct?
        if let raw = root["product"] as? [String: Any] {
            var rating: (String?, String?) = (nil, nil)
            if let ratingObject = raw["rating"] as? [String: Any] {
                rating = (stringValue(ratingObject["value"]), stringValue(ratingObject["count"]))
            }
            product = WebPageProduct(
                name: stringValue(raw["name"]), brand: stringValue(raw["brand"]), price: stringValue(raw["price"]),
                highPrice: stringValue(raw["high"]), currency: ProductCurrency.resolve(stringValue(raw["currency"]), source: url),
                availability: stringValue(raw["availability"]), sku: stringValue(raw["sku"]),
                ratingValue: rating.0, ratingCount: rating.1,
                colors: raw["colors"] as? [String], sizes: raw["sizes"] as? [String],
                selectedColor: stringValue(raw["selectedColor"]), variantTitle: stringValue(raw["variantTitle"])
            )
        }
        let title = stringValue(root["title"]) ?? product?.name ?? url.host ?? "Archived Page"
        let textLength = blocks.reduce(0) { $0 + ($1.text?.count ?? 0) + ($1.items?.joined().count ?? 0) }
        guard textLength >= 80 || product != nil || blocks.contains(where: { $0.kind == .image }) else { return nil }
        guard !needsRenderedContent(title: title, paragraphs: plainText(of: blocks, product: product)) else { return nil }

        let pageURL = url
        var stored: [(path: String, data: Data)] = []
        var pathsByKey: [String: String] = [:]
        var totalBytes = 0
        let sources = blocks.enumerated().compactMap { index, block -> (Int, String)? in
            block.kind == .image ? block.url.map { (index, $0) } : nil
        }.prefix(maximumRichImages)
        var downloaded: [Int: (Data, String, CGSize)] = [:]
        await withTaskGroup(of: (Int, (Data, String, CGSize)?).self) { group in
            var iterator = Array(sources).makeIterator()
            var running = 0
            func enqueue() {
                guard let (index, source) = iterator.next() else { return }
                running += 1
                let snapshot = source.hasPrefix("snap:") ? Int(source.dropFirst(5)).flatMap { snapshots[$0] } : nil
                group.addTask { (index, await richImage(source: source, pageURL: pageURL, snapshot: snapshot)) }
            }
            for _ in 0..<6 { enqueue() }
            while let (index, result) = await group.next() {
                running -= 1
                if let result { downloaded[index] = result }
                enqueue()
            }
        }
        var counter = 0
        for index in blocks.indices where blocks[index].kind == .image {
            guard let source = blocks[index].url, let (data, ext, size) = downloaded[index],
                  totalBytes + data.count <= maximumRichImageBytes else { blocks[index].url = nil; continue }
            let key = imageKey(source)
            if let existing = pathsByKey[key] {
                blocks[index].imagePath = existing
            } else {
                counter += 1
                let path = String(format: "img/%04d.%@", counter, ext)
                pathsByKey[key] = path
                stored.append((path, data))
                totalBytes += data.count
                blocks[index].imagePath = path
                blocks[index].width = Int(size.width)
                blocks[index].height = Int(size.height)
            }
        }
        blocks = blocks.filter { $0.kind != .image || $0.imagePath != nil }

        var leadPath: String?
        if let leadSource = stringValue(root["lead"]) {
            let key = imageKey(leadSource)
            if let existing = pathsByKey[key] {
                leadPath = existing
                if let first = blocks.firstIndex(where: { $0.kind == .image && $0.imagePath == existing }),
                   blocks[first].caption == nil {
                    blocks.remove(at: first)
                }
            } else if let (data, ext, _) = await richImage(source: leadSource, pageURL: pageURL), totalBytes + data.count <= maximumRichImageBytes {
                let path = "img/lead.\(ext)"
                stored.append((path, data))
                leadPath = path
            }
        }
        if leadPath == nil, let first = blocks.first(where: { $0.kind == .image }), let path = first.imagePath {
            leadPath = path
            if let index = blocks.firstIndex(where: { $0.kind == .image && $0.imagePath == path }), blocks[index].caption == nil {
                blocks.remove(at: index)
            }
        }

        let normalizedTitle = title.lowercased().filter { $0.isLetter || $0.isNumber }
        if let first = blocks.firstIndex(where: { $0.kind != .image }), blocks[first].kind == .heading,
           (blocks[first].text ?? "").lowercased().filter({ $0.isLetter || $0.isNumber }) == normalizedTitle {
            blocks.remove(at: first)
        }
        let paragraphs = plainText(of: blocks, product: product)
        let byline = stringValue(root["byline"])
        let document = WebPageArchiveDocument(
            version: 2,
            title: title,
            byline: byline,
            siteName: stringValue(root["siteName"]) ?? displayHost(for: url),
            sourceURL: url.absoluteString,
            fetchedAt: Date(),
            leadImagePath: leadPath,
            paragraphs: paragraphs,
            publishedAt: stringValue(root["published"]),
            summary: stringValue(root["description"]),
            blocks: blocks,
            product: product
        )
        guard let archiveData = try? createRichArchiveData(document: document, files: stored) else { return nil }
        var thumbnailData: Data?
        if let leadPath, let leadData = stored.first(where: { $0.path == leadPath })?.data, let image = UIImage(data: leadData) {
            thumbnailData = image.preparingThumbnail(of: CGSize(width: 640, height: 640))?.jpegData(compressionQuality: 0.82)
        }
        let payload = ImportPayload(
            data: archiveData,
            originalName: "\(slug(for: title)).\(fileExtension)",
            contentType: .contextPage,
            kind: .document,
            capturedAt: Date(),
            sourceURL: url.absoluteString,
            displayTitle: title,
            displaySubtitle: document.siteName,
            thumbnailData: thumbnailData
        )
        return (payload, document)
    }

    private static func richImage(source: String, pageURL: URL, snapshot: Data? = nil) async -> (Data, String, CGSize)? {
        var data: Data? = snapshot
        if snapshot != nil {
        } else if source.hasPrefix("data:") {
            guard let comma = source.firstIndex(of: ","), source[source.startIndex..<comma].contains("base64") else { return nil }
            data = Data(base64Encoded: String(source[source.index(after: comma)...]))
        } else if let url = URL(string: source), ["http", "https"].contains(url.scheme?.lowercased() ?? "") {
            var request = URLRequest(url: url)
            request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
            request.setValue(pageURL.absoluteString, forHTTPHeaderField: "Referer")
            request.setValue("image/avif,image/webp,image/png,image/jpeg,image/*;q=0.8", forHTTPHeaderField: "Accept")
            guard let (body, response) = try? await session.data(for: request),
                  let http = response as? HTTPURLResponse, http.statusCode == 200,
                  body.count <= 12 * 1_024 * 1_024 else { return nil }
            data = body
        }
        guard let data, let image = UIImage(data: data), image.size.width >= 48, image.size.height >= 32 else { return nil }
        let longest = max(image.size.width, image.size.height) * image.scale
        let resized = longest > 1_800
            ? image.preparingThumbnail(of: CGSize(width: 1_800, height: 1_800)) ?? image
            : image
        let keepsPNG = snapshot != nil || source.hasPrefix("data:") || hasAlpha(image)
        if keepsPNG, let png = resized.pngData(), png.count < 6 * 1_024 * 1_024 {
            return (png, "png", resized.size)
        }
        guard let jpeg = resized.jpegData(compressionQuality: 0.85) else { return nil }
        return (jpeg, "jpg", resized.size)
    }

    private static func hasAlpha(_ image: UIImage) -> Bool {
        guard let info = image.cgImage?.alphaInfo else { return false }
        return ![.none, .noneSkipFirst, .noneSkipLast].contains(info)
    }

    private static func createRichArchiveData(document: WebPageArchiveDocument, files: [(path: String, data: Data)]) throws -> Data {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ContextPageArchives", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let contentRoot = root.appendingPathComponent("contents", isDirectory: true)
        let archiveURL = root.appendingPathComponent("page.\(fileExtension)")
        try FileManager.default.createDirectory(at: contentRoot.appendingPathComponent("img", isDirectory: true), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let manifest = JSONEncoder.pageEncoder
        try manifest.encode(document).write(to: contentRoot.appendingPathComponent("page.json"), options: [.atomic, .completeFileProtection])
        for file in files {
            try file.data.write(to: contentRoot.appendingPathComponent(file.path), options: [.atomic, .completeFileProtection])
        }
        let archive = try Archive(url: archiveURL, accessMode: .create)
        for path in ["page.json"] + files.map(\.path) {
            try archive.addEntry(with: path, relativeTo: contentRoot)
        }
        return try Data(contentsOf: archiveURL, options: [.mappedIfSafe])
    }
}

private extension JSONEncoder {
    static var pageEncoder: JSONEncoder {
        let value = JSONEncoder()
        value.dateEncodingStrategy = .secondsSince1970
        value.outputFormatting = [.sortedKeys]
        return value
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
