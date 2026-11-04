import XCTest
@testable import VaultApp

final class WebPageMediaCaptureTests: XCTestCase {
    private let page = URL(string: "https://example.com/gallery")!

    private func item(_ kind: SocialPostMediaKind, _ name: String) -> WebPageMediaCapture.Item {
        WebPageMediaCapture.Item(kind: kind, url: URL(string: "https://cdn.example.com/\(name)")!, posterURL: nil, width: 800, height: 600)
    }

    private func capture(_ media: [WebPageMediaCapture.Item], text: Int = 80, unsavable: Bool = false) -> WebPageMediaCapture {
        WebPageMediaCapture(pageURL: page, title: "Gallery", siteName: nil, summary: "", textLength: text, media: media, hasUnsavableVideo: unsavable)
    }

    func testSinglePhotoPageBecomesThatPhoto() {
        let photo = item(.photo, "a.jpg")
        XCTAssertEqual(WebPageMediaCaptureService.classify(capture([photo])), .singleMedia(photo))
    }

    func testSingleVideoPageBecomesThatVideo() {
        let video = item(.video, "a.mp4")
        XCTAssertEqual(WebPageMediaCaptureService.classify(capture([video], unsavable: true)), .singleMedia(video))
    }

    func testStreamingPlayerPosterStaysALink() {
        XCTAssertEqual(WebPageMediaCaptureService.classify(capture([item(.photo, "poster.jpg")], unsavable: true)), .keepLink)
    }

    func testArticleWithHeroImageStaysALink() {
        XCTAssertEqual(WebPageMediaCaptureService.classify(capture([item(.photo, "hero.jpg")], text: 9_000)), .keepLink)
    }

    func testMultipleMediaPageIsArchived() {
        XCTAssertEqual(WebPageMediaCaptureService.classify(capture([item(.photo, "a.jpg"), item(.video, "b.mp4")])), .pageArchive)
        let many = (0..<5).map { item(.photo, "\($0).jpg") }
        XCTAssertEqual(WebPageMediaCaptureService.classify(capture(many, text: 3_000)), .pageArchive)
        XCTAssertEqual(WebPageMediaCaptureService.classify(capture(many, text: 20_000)), .pageArchive)
    }

    func testEmptyPageStaysALink() {
        XCTAssertEqual(WebPageMediaCaptureService.classify(capture([])), .keepLink)
    }

    func testArticleWithOneVideoSavesTheVideo() {
        let clip = item(.video, "clip.mp4")
        XCTAssertEqual(WebPageMediaCaptureService.classify(capture([clip], text: 9_000)), .singleMedia(clip))
    }

    func testParseMovesPrimaryVideoFirst() throws {
        let json = """
        {"url":"https://example.com/v","title":"V","textLength":10,"unsavableVideos":0,"primary":"https://cdn.example.com/main.mp4",
         "media":[{"kind":"photo","url":"https://cdn.example.com/1.jpg"},
                  {"kind":"video","url":"https://cdn.example.com/other.mp4"},
                  {"kind":"video","url":"https://cdn.example.com/main.mp4"}]}
        """
        let parsed = try XCTUnwrap(WebPageMediaCaptureService.parse(json, pageURL: page))
        XCTAssertEqual(parsed.media.map(\.url.lastPathComponent), ["main.mp4", "1.jpg", "other.mp4"])
        XCTAssertEqual(WebPageMediaCaptureService.classify(parsed), .pageArchive)
    }

    func testDirectLinkMediaExtensionsAreRecognised() {
        XCTAssertTrue(VaultViewModel.hasMediaFileExtension(URL(string: "https://files.example.com/a/clip.MP4?dl=1")!))
        XCTAssertTrue(VaultViewModel.hasMediaFileExtension(URL(string: "https://files.example.com/a/clip.webm")!))
        XCTAssertFalse(VaultViewModel.hasMediaFileExtension(URL(string: "https://example.com/watch")!))
        XCTAssertFalse(VaultViewModel.hasMediaFileExtension(URL(string: "https://example.com/page.html")!))
    }

    func testParseDeduplicatesAndRejectsNonHTTPMedia() throws {
        let json = """
        {"url":"https://example.com/final","title":" Trip ","site":"","summary":"Photos","textLength":42,"unsavableVideos":0,
         "media":[{"kind":"photo","url":"https://cdn.example.com/1.jpg","w":1200,"h":800},
                  {"kind":"photo","url":"https://cdn.example.com/1.jpg"},
                  {"kind":"photo","url":"blob:https://example.com/x"},
                  {"kind":"video","url":"https://cdn.example.com/2.mp4","poster":"https://cdn.example.com/2.jpg"}]}
        """
        let parsed = try XCTUnwrap(WebPageMediaCaptureService.parse(json, pageURL: page))
        XCTAssertEqual(parsed.pageURL.absoluteString, "https://example.com/final")
        XCTAssertEqual(parsed.title, "Trip")
        XCTAssertNil(parsed.siteName)
        XCTAssertEqual(parsed.media.map(\.kind), [.photo, .video])
        XCTAssertEqual(parsed.media[1].posterURL?.lastPathComponent, "2.jpg")

        let metadata = WebPageMediaCaptureService.archiveMetadata(for: parsed)
        XCTAssertEqual(metadata.platform, "example.com")
        XCTAssertEqual(metadata.authorDisplayName, "Trip")
        XCTAssertEqual(metadata.text, "Trip\n\nPhotos")
        XCTAssertEqual(metadata.media.count, 2)
        XCTAssertFalse(metadata.postID.isEmpty)
    }

    /// Loads a real page in WKWebView and archives it. Set
    /// `TEST_RUNNER_WEB_CAPTURE_FIXTURE` to a served gallery page to run.
    @MainActor
    func testLiveCaptureArchivesEveryRenderedPhotoAndVideo() async throws {
        guard let raw = ProcessInfo.processInfo.environment["WEB_CAPTURE_FIXTURE"],
              let base = URL(string: raw) else {
            throw XCTSkip("No web capture fixture server")
        }
        let capturedGallery = await WebPageMediaCaptureService.capture(url: base.appendingPathComponent("gallery.html"))
        let gallery = try XCTUnwrap(capturedGallery)
        XCTAssertEqual(gallery.media.filter { $0.kind == .photo }.count, 3, "\(gallery.media)")
        XCTAssertEqual(gallery.media.filter { $0.kind == .video }.count, 1, "\(gallery.media)")
        XCTAssertEqual(WebPageMediaCaptureService.classify(gallery), .pageArchive)

        let archived = await SocialPostArchiveService.makeImportPayload(
            from: WebPageMediaCaptureService.archiveMetadata(for: gallery),
            allowsPartialMedia: true
        )
        let payload = try XCTUnwrap(archived)
        XCTAssertEqual(payload.contentType, .contextSocialPost)
        let archiveURL = FileManager.default.temporaryDirectory.appendingPathComponent("capture-\(UUID()).contextpost")
        try payload.data.write(to: archiveURL)
        defer { try? FileManager.default.removeItem(at: archiveURL) }
        let loaded = try SocialPostArchiveService.loadArchive(at: archiveURL)
        defer { loaded.removeExtractedFiles() }
        XCTAssertEqual(loaded.document.media.map(\.kind), [.video, .photo, .photo, .photo])

        let capturedSingle = await WebPageMediaCaptureService.capture(url: base.appendingPathComponent("single.html"))
        let single = try XCTUnwrap(capturedSingle)
        guard case .singleMedia(let photo) = WebPageMediaCaptureService.classify(single) else {
            return XCTFail("Expected single photo, got \(single.media)")
        }
        XCTAssertEqual(photo.url.lastPathComponent, "big.jpg")

        let capturedPlayer = await WebPageMediaCaptureService.capture(url: base.appendingPathComponent("stream.html"))
        let player = try XCTUnwrap(capturedPlayer)
        XCTAssertEqual(WebPageMediaCaptureService.classify(player), .keepLink)
    }
}
