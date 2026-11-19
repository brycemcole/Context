import XCTest
import UniformTypeIdentifiers
import ZIPFoundation
import WebKit
@testable import VaultApp

final class WebPageAndLinkRotTests: XCTestCase {
    func testLinkeeperIdentityIgnoresTrackingButKeepsProductVariants() throws {
        let first = try XCTUnwrap(URL(string: "https://EXAMPLE.com:443/item?id=1&utm_source=email#top"))
        let second = try XCTUnwrap(URL(string: "https://example.com/item?id=1&fbclid=abc"))
        let different = try XCTUnwrap(URL(string: "https://example.com/item?id=2"))
        XCTAssertEqual(LinkeeperImport.identity(for: first), LinkeeperImport.identity(for: second))
        XCTAssertNotEqual(LinkeeperImport.identity(for: first), LinkeeperImport.identity(for: different))
    }

    @MainActor
    func testRenderedExtractionUsesJavaScriptPopulatedContent() async throws {
        let page = WebPage()
        let html = """
        <html><head><title>Product</title></head><body><main>Powered and protected by</main>
        <script>setTimeout(() => { document.querySelector('main').innerText = 'Black leather jacket with a zip fastening, two pockets and a cotton lining.'; }, 100);</script>
        </body></html>
        """
        for try await _ in page.load(html: html) {}
        try await Task.sleep(for: .milliseconds(400))
        let rendered = try await page.callJavaScript(WebPageArchiveService.renderedHTMLScript) as? String
        let content = try XCTUnwrap(rendered)
        let paragraphs = WebPageArchiveService.extractParagraphs(from: content)
        XCTAssertFalse(WebPageArchiveService.needsRenderedContent(title: "Product", paragraphs: paragraphs))
        XCTAssertTrue(paragraphs.contains { $0.contains("Black leather jacket") })
        XCTAssertFalse(paragraphs.contains { $0.contains("Powered and protected") })
    }

    func testChallengePagesRequireRenderedContent() {
        XCTAssertTrue(WebPageArchiveService.needsRenderedContent(title: "FARFETCH", paragraphs: ["Powered and protected by", "Please enable JavaScript and cookies to continue."]))
        XCTAssertTrue(WebPageArchiveService.needsRenderedContent(title: "Just a moment...", paragraphs: [String(repeating: "Checking your browser. ", count: 100)]))
        XCTAssertTrue(WebPageArchiveService.needsRenderedContent(title: "SSENSE", paragraphs: []))
        XCTAssertFalse(WebPageArchiveService.needsRenderedContent(title: "Leather jacket", paragraphs: ["Black leather jacket with a zip fastening, two pockets and a cotton lining."]))
        XCTAssertFalse(WebPageArchiveService.needsRenderedContent(title: "How CAPTCHA works", paragraphs: [String(repeating: "An article about website security and browser verification. ", count: 50)]))
    }

    func testImageCandidatesHandleMetadataAndProductImages() throws {
        let html = """
        <html><head>
        <meta content = '/images/hero.jpg?a=1&amp;b=2' property = 'og:image'>
        <meta NAME=twitter:image CONTENT=//cdn.example.com/second.webp>
        <script type='application/ld+json'>{"@type":"Product","image":["/product.jpg"]}</script>
        </head><body><main><img data-src='../fallback.jpg'></main></body></html>
        """
        let base = try XCTUnwrap(URL(string: "https://example.com/shop/item"))
        XCTAssertEqual(WebPageArchiveService.imageCandidates(in: html, pageURL: base).map(\.absoluteString), [
            "https://example.com/images/hero.jpg?a=1&b=2",
            "https://cdn.example.com/second.webp",
            "https://example.com/product.jpg",
            "https://example.com/fallback.jpg"
        ])
        XCTAssertEqual(WebPageArchiveService.metaContent(in: html, keys: ["og:image"]), "/images/hero.jpg?a=1&b=2")
    }

    func testShortProductPageCanBeArchived() {
        let html = """
        <html><head><title>Store title must not become body</title>
        <meta name="description" content="A handmade brass lamp."></head>
        <body><main><h1>Small brass lamp</h1><p>Made in Denmark.</p></main></body></html>
        """
        let paragraphs = WebPageArchiveService.extractParagraphs(from: html)
        XCTAssertTrue(paragraphs.contains("A handmade brass lamp."))
        XCTAssertTrue(paragraphs.contains("Made in Denmark."))
        XCTAssertFalse(paragraphs.contains { $0.contains("Store title") })
    }

    func testLinkeeperImportFlattensFoldersAndPreservesURLs() throws {
        let text = """
        ## Ungrouped Bookmarks
        4/23/2025, 1:43:16 PM - [A [special] title](https://example.com/a_(b)?x=1&&y=2)
        ## Clothes (tshirt.fill, brown)
        4/10/2025, 12:19:59 PM - [Second](https://example.com/second) - ❤️
        4/10/2025, 12:19:59 PM - [Duplicate](https://example.com/second)
        4/10/2025, 12:19:59 PM - [Unsafe](javascript:alert(1))
        Unrecognized text
        """
        let result = try LinkeeperImport.parse(text)
        XCTAssertEqual(result.bookmarks.count, 2)
        XCTAssertEqual(result.skipped, 3)
        XCTAssertEqual(result.bookmarks[0].title, "A [special] title")
        XCTAssertEqual(result.bookmarks[0].url.absoluteString, "https://example.com/a_(b)?x=1&&y=2")
        XCTAssertNotNil(result.bookmarks[0].savedAt)
        XCTAssertEqual(result.bookmarks[1].title, "Second")
    }

    func testLinkeeperImportKeepsHeadingsAndRejoinsWrappedCaptions() throws {
        let text = """
        ## Japan Travel
        8/19/2026, 12:08:35 AM - [@bethjamiie – coffee in Tokyo](https://www.instagram.com/reel/DcOB4h4Ima4/)

        ## Fashion & Lifestyle
        10/2/2024, 5:32:34 PM - [@article_oneness – .  【HERILL】  New Arrival.

        Cotton twill Weekend jacket
        24-011-HL-8060-…](https://www.instagram.com/p/DAphE1Lz83r/)
        """
        let result = try LinkeeperImport.parse(text)
        XCTAssertEqual(result.categories, ["Japan Travel", "Fashion & Lifestyle"])
        XCTAssertEqual(result.bookmarks.count, 2)
        XCTAssertEqual(result.skipped, 0)
        XCTAssertEqual(result.bookmarks[0].category, "Japan Travel")
        XCTAssertEqual(result.bookmarks[1].category, "Fashion & Lifestyle")
        XCTAssertEqual(
            result.bookmarks[1].url.absoluteString,
            "https://www.instagram.com/p/DAphE1Lz83r/"
        )
        XCTAssertTrue(result.bookmarks[1].title.contains("Cotton twill Weekend jacket"))
    }

    func testLinkeeperImportRejectsCredentialsAndEmptyHosts() throws {
        let result = try LinkeeperImport.parse("""
        date - [Credentials](https://user:password@example.com)
        date - [Missing host](https:relative)
        date - [](https://example.com)
        """)
        XCTAssertEqual(result.skipped, 2)
        XCTAssertEqual(result.bookmarks.count, 1)
        XCTAssertEqual(result.bookmarks.first?.title, "example.com")
        XCTAssertNil(result.bookmarks.first?.savedAt)
    }

    // MARK: Manga gap detector

    private func comic(
        _ number: Double?,
        folderID: UUID?,
        deleted: Bool = false,
        duplicate: Bool = false
    ) -> VaultEntry {
        VaultEntry(
            id: UUID(),
            originalName: "chapter.cbz",
            contentTypeIdentifier: UTType.zip.identifier,
            importedAt: Date(),
            plainByteCount: 1,
            encryptedByteCount: 1,
            blobName: "x.vaultblob",
            kind: .comic,
            folderID: folderID,
            deletedAt: deleted ? Date() : nil,
            bookChapter: number,
            isEphemeralDuplicate: duplicate ? true : nil
        )
    }

    func testGapDetectorFindsMissingRuns() {
        XCTAssertEqual(MangaGapDetector.gaps(in: [1, 2, 3]), [])
        XCTAssertEqual(MangaGapDetector.gaps(in: [1, 2, 5, 8]), [
            .init(start: 3, end: 4),
            .init(start: 6, end: 7)
        ])
        // A library holding only 4–5 is almost certainly missing the opening
        // run — flagging the unowned prefix is the point of the report.
        XCTAssertEqual(MangaGapDetector.gaps(in: [4, 5]), [.init(start: 1, end: 3)])
        XCTAssertEqual(MangaGapDetector.gaps(in: []), [])
    }

    func testInterludeChaptersFillTheirSlot() {
        XCTAssertEqual(MangaGapDetector.chapterSlot(25.5), 25)
        XCTAssertEqual(MangaGapDetector.chapterSlot(0), nil)
        XCTAssertEqual(MangaGapDetector.chapterSlot(-3), nil)
        XCTAssertEqual(MangaGapDetector.gaps(in: [24, 25, 26]), [.init(start: 1, end: 23)])
        XCTAssertTrue(MangaGapDetector.gaps(in: [24, 26]).contains(.init(start: 25, end: 25)))
    }

    func testSeriesReportSkipsDeletedDuplicatesAndOtherFolders() throws {
        let folderID = UUID()
        let otherFolderID = UUID()
        let entries = [
            comic(1, folderID: folderID),
            comic(2, folderID: folderID),
            comic(4, folderID: folderID),
            comic(5, folderID: folderID, deleted: true),
            comic(5, folderID: folderID, duplicate: true),
            comic(9, folderID: otherFolderID),
            comic(nil, folderID: folderID)
        ]
        let folder = VaultFolder(id: folderID, name: "One Piece", createdAt: Date())
        let report = MangaGapDetector.report(folder: folder, entries: entries)

        XCTAssertEqual(report.missing, [.init(start: 3, end: 3)])
        XCTAssertEqual(report.summary, "Missing 1 chapter: #3")
        XCTAssertEqual(report.presentNumbers, [1, 2, 4])
    }

    // MARK: Wayback availability parsing

    func testWaybackAvailabilityParsingAcceptsSuccessfulCaptures() throws {
        let json = #"""
        {"url": "https://example.com/page", "archived_snapshots": {"closest": {"status": "200", "available": true, "url": "https://web.archive.org/web/20240102150405/https://example.com/page", "timestamp": "20240102150405"}}}
        """#
        let snapshot = try XCTUnwrap(
            WaybackMachineService.parseAvailability(Data(json.utf8), requestedURL: URL(string: "https://example.com/page")!)
        )
        XCTAssertEqual(
            snapshot.url.absoluteString,
            "https://web.archive.org/web/20240102150405/https://example.com/page"
        )
        XCTAssertEqual(Calendar.current.component(.year, from: snapshot.capturedAt), 2024)
    }

    func testWaybackAvailabilityParsingRejectsRedirectsAndGarbage() {
        let redirect = #"""
        {"archived_snapshots": {"closest": {"status": "302", "url": "https://web.archive.org/web/1/https://example.com", "timestamp": "20240102150405"}}}
        """#
        XCTAssertNil(
            WaybackMachineService.parseAvailability(Data(redirect.utf8), requestedURL: URL(string: "https://example.com")!)
        )
        XCTAssertNil(
            WaybackMachineService.parseAvailability(Data("not json".utf8), requestedURL: URL(string: "https://example.com")!)
        )
    }

    // MARK: Web page extraction

    private let articleHTML = #"""
    <!doctype html>
    <html><head>
    <title>Site Junk Title</title>
    <meta property="og:title" content="The Real &amp; Honest Headline">
    <meta property="og:site_name" content="Example News">
    <meta name="author" content="Jane Reporter">
    <meta property="og:image" content="/hero.jpg">
    <script>var tracking = "<p>script paragraph that is long enough to be text</p>";</script>
    <style>.nav { color: red }</style>
    </head>
    <body>
    <nav><ul><li>Home</li><li>About us page link</li></ul></nav>
    <article>
    <h1>The Real &amp; Honest Headline</h1>
    <p>This is the first paragraph of the article and it is definitely long enough to qualify as content for the archive.</p>
    <p>&#8220;Fancy&#8221; quotes &#8212; dashes &#8212; and &#8230; ellipses survive entity decoding.</p>
    <aside>Related stories sidebar block that is long enough to be filtered as boilerplate text.</aside>
    <p>Short line.</p>
    <p>A closing paragraph with enough length once again to prove that multiple paragraphs land in the readable output.</p>
    </article>
    <footer><p>Copyright notice paragraph that is long enough to be removed by the footer strip.</p></footer>
    </body></html>
    """#

    func testTitleExtractionPrefersOpenGraphAndDecodesEntities() {
        XCTAssertEqual(
            WebPageArchiveService.extractTitle(from: articleHTML),
            "The Real & Honest Headline"
        )
        XCTAssertEqual(
            WebPageArchiveService.extractTitle(from: "<html><head><title>Plain &amp; Simple</title></head></html>"),
            "Plain & Simple"
        )
    }

    func testParagraphExtractionDropsBoilerplateAndDecodesEntities() {
        let paragraphs = WebPageArchiveService.extractParagraphs(from: articleHTML)

        XCTAssertTrue(paragraphs.contains { $0.contains("first paragraph of the article") })
        XCTAssertTrue(paragraphs.contains { $0.contains("closing paragraph") })
        // Script bodies, navigation, aside/footer boilerplate, and the short
        // line all fail the readability pass.
        XCTAssertFalse(paragraphs.contains { $0.contains("tracking") })
        XCTAssertFalse(paragraphs.contains { $0.contains("Home") })
        XCTAssertFalse(paragraphs.contains { $0.contains("Related stories") })
        XCTAssertFalse(paragraphs.contains { $0.contains("Copyright notice") })
        XCTAssertFalse(paragraphs.contains { $0 == "Short line." })
        // Entity decoding turned references into real characters.
        XCTAssertTrue(paragraphs.contains { $0.contains("\u{201C}Fancy\u{201D}") && $0.contains("\u{2014}") })
    }

    func testEntityDecodingHandlesNumericAndNamedReferences() {
        XCTAssertEqual(WebPageArchiveService.decodeEntities("A &amp; B &lt; C &#65;&#x42;"), "A & B < C AB")
        XCTAssertEqual(WebPageArchiveService.decodeEntities("&amp;lt;"), "&lt;")
        XCTAssertEqual(WebPageArchiveService.decodeEntities("&#x1F600;"), "\u{1F600}")
    }

    func testMetaContentToleratesAttributeOrder() {
        let html = "<head><meta content=\"Second Page\" property=\"og:title\"><meta name=\"viewport\" content=\"width=device-width\"></head>"
        XCTAssertEqual(WebPageArchiveService.metaContent(in: html, keys: ["og:title"]), "Second Page")
    }

    func testSlugProducesFilesystemSafeNames() {
        XCTAssertEqual(WebPageArchiveService.slug(for: "Hello, World! — A Story"), "hello-world-a-story")
        XCTAssertEqual(WebPageArchiveService.slug(for: "???"), "archived-page")
    }

    // MARK: Page archive round trip

    func testPageArchiveRoundTripsThroughZip() throws {
        let document = WebPageArchiveDocument(
            version: WebPageArchiveService.documentVersion,
            title: "Round Trip",
            byline: "Author",
            siteName: "Site",
            sourceURL: "https://example.com/round-trip",
            fetchedAt: Date(timeIntervalSince1970: 1_700_000_000),
            leadImagePath: nil,
            paragraphs: ["First paragraph text.", "Second paragraph text."]
        )
        let data = try archiveDataForTesting(document: document)
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("page-test-\(UUID().uuidString).\(WebPageArchiveService.fileExtension)")
        try data.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }

        let loaded = try WebPageArchiveService.loadPage(at: url)
        defer { loaded.removeExtractedFiles() }

        XCTAssertEqual(loaded.document, document)
        XCTAssertNil(loaded.heroURL)
        XCTAssertEqual(WebPageArchiveService.searchableText(for: loaded.document), "First paragraph text. Second paragraph text.")
    }

    func testPageEntriesAreRecognizedLikeSocialPosts() {
        XCTAssertEqual(VaultStore.kind(for: .contextPage), .document)
        XCTAssertTrue(VaultOCRService.supports(.contextPage) == false)
        let entry = VaultEntry(
            id: UUID(),
            originalName: "story.\(WebPageArchiveService.fileExtension)",
            contentTypeIdentifier: UTType.data.identifier,
            importedAt: Date(),
            plainByteCount: 1,
            encryptedByteCount: 1,
            blobName: "x.vaultblob",
            kind: .document,
            folderID: nil,
            deletedAt: nil
        )
        XCTAssertTrue(entry.isWebPageArchive)
    }

    /// Mirrors `SocialPostArchiveService.createArchiveDataForTesting` so the
    /// round trip exercises the real ZIP layout without hitting the network.
    private func archiveDataForTesting(document: WebPageArchiveDocument) throws -> Data {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("PageArchiveTest-\(UUID().uuidString)", isDirectory: true)
        let contentRoot = root.appendingPathComponent("contents", isDirectory: true)
        let archiveURL = root.appendingPathComponent("page.\(WebPageArchiveService.fileExtension)")
        try FileManager.default.createDirectory(at: contentRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        try encoder.encode(document).write(to: contentRoot.appendingPathComponent("page.json"))
        let archive = try Archive(url: archiveURL, accessMode: .create)
        try archive.addEntry(with: "page.json", relativeTo: contentRoot)
        return try Data(contentsOf: archiveURL)
    }

    func testRichBlocksKeepStructureAndOlderArchivesStillDecode() throws {
        let raw: [[String: Any]] = [
            ["t": "h", "x": "Method", "l": 2],
            ["t": "p", "x": "See the figure.", "m": "See the **figure**."],
            ["t": "img", "s": 0, "a": "Chart", "c": "Loss by epoch", "iw": 400, "ih": 220],
            ["t": "table", "r": [["a", "b"], ["1", "2"]], "th": true],
            ["t": "ol", "i": ["one", "two"]]
        ]
        let blocks = WebPageArchiveService.blocks(from: raw)
        XCTAssertEqual(blocks.map(\.kind), [.heading, .paragraph, .image, .table, .orderedList])
        XCTAssertEqual(blocks[2].url, "snap:0")
        XCTAssertEqual(blocks[1].markdown, "See the **figure**.")
        let text = WebPageArchiveService.plainText(of: blocks, product: WebPageProduct(name: "Widget"))
        XCTAssertEqual(text.first, "Widget")
        XCTAssertTrue(text.contains("Loss by epoch"))
        XCTAssertTrue(text.contains("a | b"))
        XCTAssertEqual(WebPageArchiveService.imageKey("https://x.com/a_600x.jpg?v=3"), WebPageArchiveService.imageKey("https://x.com/a_1600x.jpg"))

        let legacy = Data(#"{"version":1,"title":"Old","sourceURL":"https://example.com","fetchedAt":1,"paragraphs":["Body text"]}"#.utf8)
        let decoder = JSONDecoder()
        let document = try decoder.decode(WebPageArchiveDocument.self, from: legacy)
        XCTAssertNil(document.blocks)
        XCTAssertEqual(document.paragraphs, ["Body text"])
    }
}

final class StoreLinkArchiveTests: XCTestCase {
    private func productDocument(_ product: WebPageProduct?) -> WebPageArchiveDocument {
        WebPageArchiveDocument(
            version: 2, title: "Evening Coach Overshirt | Our Legacy", byline: nil, siteName: "Our Legacy",
            sourceURL: "https://ourlegacy.com/evening-coach-overshirt", fetchedAt: Date(timeIntervalSince1970: 1_800_000_000),
            leadImagePath: nil, paragraphs: ["A boxy overshirt in brushed virgin wool."], summary: "Boxy wool overshirt.",
            product: product
        )
    }

    func testStructuredProductBecomesListingWithShoppingDetails() throws {
        let document = productDocument(WebPageProduct(
            name: "Evening Coach Overshirt", brand: "Our Legacy", price: "290.00", currency: "EUR",
            availability: "In Stock", sku: "M2246EB",
            sizes: ["46", "48", "50", "52"], soldOutSizes: ["50"], colors: ["Black", "Grey Melange"],
            material: "100% Virgin Wool", category: "Shirts", originalPrice: "410.00"
        ))
        let url = try XCTUnwrap(URL(string: document.sourceURL))
        XCTAssertTrue(StoreLinkArchiveService.hasStructuredListing(document))
        let listing = StoreLinkArchiveService.structuredListing(from: document, url: url)
        XCTAssertEqual(listing.itemName, "Evening Coach Overshirt")
        XCTAssertEqual(listing.brand, "Our Legacy")
        XCTAssertEqual(listing.sizes, ["46", "48", "50", "52"])
        XCTAssertEqual(listing.soldOutSizes, ["50"])
        XCTAssertEqual(listing.colors, ["Black", "Grey Melange"])
        XCTAssertEqual(listing.material, "100% Virgin Wool")
        XCTAssertTrue(listing.isOnSale)
        XCTAssertEqual(listing.discountPercent, 29)
        XCTAssertFalse(listing.isSoldOut)
        XCTAssertNotNil(StoreLinkArchiveService.originalPriceText(listing))
        let search = StoreLinkArchiveService.searchableText(for: listing)
        XCTAssertTrue(search.contains("Grey Melange"))
        XCTAssertTrue(search.contains("Sizes 46 48 50 52"))
        var stored = document
        stored.store = listing
        XCTAssertTrue(WebPageArchiveService.searchableText(for: stored)?.hasPrefix("Our Legacy · Evening Coach Overshirt") == true)
    }

    func testPageWithoutPricedProductIsNotAStructuredListing() {
        XCTAssertFalse(StoreLinkArchiveService.hasStructuredListing(productDocument(nil)))
        XCTAssertFalse(StoreLinkArchiveService.hasStructuredListing(productDocument(WebPageProduct(name: "Overshirt"))))
    }

    func testListingSavedBeforeVariantFieldsStillDecodes() throws {
        let legacy = #"{"itemName":"Geobasket","brand":"Rick Owens","price":"650","currency":"USD","size":"42","storeName":"Grailed"}"#
        let listing = try JSONDecoder().decode(StoreListing.self, from: Data(legacy.utf8))
        XCTAssertEqual(listing.size, "42")
        XCTAssertNil(listing.sizes)
        XCTAssertFalse(listing.isOnSale)
        XCTAssertNil(listing.discountPercent)
    }

    func testSoldOutAvailabilityAndSocialHostsAreRecognised() throws {
        var listing = StoreListing(itemName: "Boot")
        listing.availability = "Out Of Stock"
        XCTAssertTrue(listing.isSoldOut)
        XCTAssertTrue(StoreLinkArchiveService.isBlockedHost(try XCTUnwrap(URL(string: "https://www.instagram.com/p/abc"))))
        XCTAssertFalse(StoreLinkArchiveService.isBlockedHost(try XCTUnwrap(URL(string: "https://www.ssense.com/en-us/men/product/x"))))
    }
}
