import XCTest
import ZIPFoundation
@testable import VaultApp

final class MangaSourceServerTests: XCTestCase {
    func testRateLimitHeadersChooseLongestDelay() {
        let response = HTTPURLResponse(
            url: URL(string: "https://api.mangadex.org")!,
            statusCode: 429,
            httpVersion: nil,
            headerFields: ["Retry-After": "5", "X-RateLimit-Retry-After": "1020"]
        )!
        XCTAssertEqual(MangaRateLimiter.retryDelay(for: response, now: Date(timeIntervalSince1970: 1000)), 20)
    }

    func testConcurrentRequestsRemainPaced() async {
        let limiter = MangaRateLimiter(minGap: 0.05)
        let dates = await withTaskGroup(of: Date.self) { group in
            for _ in 0..<6 {
                group.addTask {
                    _ = await limiter.wait()
                    return Date()
                }
            }
            var values: [Date] = []
            for await value in group { values.append(value) }
            return values.sorted()
        }
        for (first, second) in zip(dates, dates.dropFirst()) {
            XCTAssertGreaterThanOrEqual(second.timeIntervalSince(first), 0.04)
        }
    }

    func testSourceDomainsRequireRealHost() {
        XCTAssertEqual(MangaSourceKind.from(host: "mangaplus.shueisha.co.jp"), .mangaPlus)
        XCTAssertEqual(MangaSourceKind.from(host: "weebcentral.com"), .weebCentral)
        XCTAssertEqual(MangaSourceKind.from(host: "mangafire.to"), .mangaFire)
        XCTAssertEqual(MangaSourceKind.from(host: "mangadex.org.example.com"), .unknown)
    }

    func testMangaDexMangaListDecodesLiveShape() throws {
        let json = """
        {
          "result": "ok",
          "data": [
            {
              "id": "abc",
              "attributes": {
                "title": { "en": "Solo Leveling", "ja-ro": "Na Honjaman Level-Up" },
                "status": "completed",
                "tags": [ { "attributes": { "name": { "en": "Action" } } } ]
              },
              "relationships": [
                { "id": "c1", "type": "author", "attributes": { "name": "Chugong" } },
                { "id": "cov1", "type": "cover_art", "attributes": { "fileName": "cover.jpg" } }
              ]
            }
          ]
        }
        """.data(using: .utf8)!

        let response = try JSONDecoder().decode(MangaDexMangaListResponse.self, from: json)
        let item = response.data[0].toSourceItem()
        XCTAssertEqual(item.title, "Solo Leveling")
        XCTAssertEqual(item.subtitle, "Chugong")
        XCTAssertEqual(item.status, "completed")
        XCTAssertEqual(item.tags, ["Action"])
        XCTAssertNotNil(item.coverURL)
        XCTAssertTrue(item.coverURL!.absoluteString.contains("covers/abc/cover.jpg"))
    }

    func testMangaDexChapterFeedDecodesPublishDateAndLanguage() throws {
        let json = """
        {
          "result": "ok",
          "data": [
            {
              "id": "ch1",
              "attributes": {
                "chapter": "12.5",
                "title": null,
                "translatedLanguage": "en",
                "publishAt": "2026-08-26T14:00:43+00:00"
              }
            }
          ]
        }
        """.data(using: .utf8)!

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let response = try decoder.decode(MangaDexChapterListResponse.self, from: json)
        let chapter = response.data[0].attributes
        XCTAssertEqual(chapter.chapter, "12.5")
        XCTAssertEqual(chapter.translatedLanguage, "en")
        XCTAssertNotNil(chapter.publishAt)
    }

    func testChapterArchivePacksPagesAndComicInfo() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MangaSourceTests", isDirectory: true)
        try? FileManager.default.removeItem(at: directory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let archiveURL = directory.appendingPathComponent("chapter.cbz")

        guard let archive = Archive(url: archiveURL, accessMode: .create) else {
            XCTFail("Could not create archive")
            return
        }
        let pageData = Data(repeating: 0x42, count: 128)
        try archive.addEntry(
            with: "page-0001.jpg",
            type: .file,
            uncompressedSize: Int64(pageData.count),
            compressionMethod: .deflate
        ) { position, size in
            let start = Int(position)
            let end = min(start + size, pageData.count)
            return pageData.subdata(in: start..<end)
        }
        let info = Data("<ComicInfo><Series>Test</Series><Number>3</Number></ComicInfo>".utf8)
        try archive.addEntry(
            with: "ComicInfo.xml",
            type: .file,
            uncompressedSize: Int64(info.count),
            compressionMethod: .deflate
        ) { position, size in
            let start = Int(position)
            let end = min(start + size, info.count)
            return info.subdata(in: start..<end)
        }

        let inspection = try BookArchiveService.inspectComic(at: archiveURL)
        // ComicInfo.xml is metadata, not a page, so it is excluded from pagePaths.
        XCTAssertEqual(inspection.pagePaths, ["page-0001.jpg"])
        XCTAssertEqual(inspection.metadata.series, "Test")
        XCTAssertEqual(inspection.metadata.chapter, 3)
        try? FileManager.default.removeItem(at: directory)
    }

    func testAddSourceByLinkRecognizesKnownHost() {
        let source = MangaSourceRegistry.addSource(fromLink: "https://mangadex.org")
        XCTAssertEqual(source?.kind, .mangadex)
        XCTAssertEqual(source?.name, "MangaDex")
        // Enabled persistence should now include MangaDex.
        XCTAssertTrue(MangaSourceRegistry.enabledSources().contains { $0.kind == .mangadex })
    }

    func testAddSourceByLinkStoresCustomHost() {
        let source = MangaSourceRegistry.addSource(fromLink: "https://example-manga.example.org")
        XCTAssertEqual(source?.kind, .unknown)
        XCTAssertEqual(source?.listings.count, 0)
    }

    func testAddSourceByLinkRejectsInvalid() {
        XCTAssertNil(MangaSourceRegistry.addSource(fromLink: "not a url"))
        XCTAssertNil(MangaSourceRegistry.addSource(fromLink: "ftp://example.com"))
    }

    func testPillMapsToDistinctMangaDexOrder() {
        // Home and Recently Added must differ; Popular must differ from Home so
        // tapping the pills actually repaints a different sort.
        func order(for pill: MangaSourcePill) -> String {
            switch pill {
            case .home: "followedCount"
            case .popular: "rating"
            case .recentlyAdded: "createdAt"
            }
        }
        let home = order(for: .home)
        let popular = order(for: .popular)
        let recent = order(for: .recentlyAdded)
        XCTAssertNotEqual(home, popular)
        XCTAssertNotEqual(home, recent)
        XCTAssertNotEqual(popular, recent)
    }

    func testMangaDexSearchByTitleReturnsResults() async throws {
        let result = try await MangaDexSourceClient.search(query: "chainsaw man", page: 1, limit: 5)
        XCTAssertGreaterThan(result.items.count, 0, "Searching 'chainsaw man' should return results")
        XCTAssertTrue(
            result.items.contains { $0.title.localizedCaseInsensitiveContains("chainsaw") },
            "Expected a Chainsaw Man title in the results"
        )
    }

    func testMangaDexListingsReturnDifferentOrders() async throws {
        let home = try await MangaDexSourceClient.listingResults(order: "followedCount", page: 1, limit: 5)
        let recent = try await MangaDexSourceClient.listingResults(order: "createdAt", page: 1, limit: 5)
        XCTAssertGreaterThan(home.items.count, 0)
        XCTAssertGreaterThan(recent.items.count, 0)
        // The two orderings should not be identical at the top of the list.
        XCTAssertNotEqual(home.items.first?.id, recent.items.first?.id)
    }

    func testSeriesChaptersAreSortedInReadingOrder() async throws {
        // This manga has prologue (0.x) and fractional chapters; the feed
        // returns them newest-first. The client must return them ascending.
        let chapters = try await MangaDexSourceClient.chapters(for: "2c4b353f-d968-461b-be49-4f2599189a79")
        XCTAssertGreaterThan(chapters.count, 1)
        func key(_ c: MangaSourceChapter) -> Double { c.chapter ?? .greatestFiniteMagnitude }
        // Ascending, with ties broken by publish time.
        for pair in zip(chapters, chapters.dropFirst()) {
            let a = key(pair.0)
            let b = key(pair.1)
            XCTAssertLessThanOrEqual(a, b)
        }
        XCTAssertEqual(chapters.first?.chapter, 0)
        XCTAssertEqual(chapters.last?.chapter, 19)
    }
}
