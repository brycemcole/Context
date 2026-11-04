import AVFoundation
import CoreImage
import XCTest
@testable import VaultApp

final class SocialPostArchiveTests: XCTestCase {
    @MainActor
    func testArchivedVideoPreparesBeforeOpeningAndReusesDecodedPoster() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mp4")
        defer { try? FileManager.default.removeItem(at: url) }
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: 64,
            AVVideoHeightKey: 64
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: 64,
            kCVPixelBufferHeightKey as String: 64
        ])
        writer.add(input)
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        var buffer: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(kCFAllocatorDefault, 64, 64, kCVPixelFormatType_32BGRA, nil, &buffer), kCVReturnSuccess)
        let pixelBuffer = try XCTUnwrap(buffer)
        CIContext().render(CIImage(color: CIColor(red: 1, green: 0, blue: 0)), to: pixelBuffer)
        for frame in 0..<30 {
            let deadline = Date().addingTimeInterval(5)
            while !input.isReadyForMoreMediaData && Date() < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertTrue(input.isReadyForMoreMediaData)
            XCTAssertTrue(adaptor.append(pixelBuffer, withPresentationTime: CMTime(value: Int64(frame), timescale: 30)))
        }
        input.markAsFinished()
        await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed)

        let cache = ArchivedPostPlaybackCache()
        let preview = cache.playback(for: url)
        await preview.preparePoster()
        let deadline = Date().addingTimeInterval(5)
        while preview.player.currentItem?.status == .unknown && Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNotNil(preview.poster)
        XCTAssertEqual(preview.player.currentItem?.status, .readyToPlay)
        XCTAssertEqual(preview.player.rate, 0)
        XCTAssertEqual(preview.player.currentTime(), .zero)
        let fullscreen = cache.playback(for: url)
        XCTAssertTrue(fullscreen === preview)
        XCTAssertTrue(fullscreen.poster === preview.poster)
        fullscreen.play()
        XCTAssertEqual(fullscreen.player.rate, 1)
        fullscreen.player.pause()
    }

    func testSharePolicyRoutesSupportedSocialPostsThroughCompleteArchivePath() throws {
        let urls = [
            "https://x.com/example/status/2084230730755002839?s=46",
            "https://www.instagram.com/p/Carousel123/?igsh=test",
            "https://www.instagram.com/reel/Reel123/",
            "https://www.instagram.com/stories/storyuser/123456789/",
            "https://www.instagram.com/share/reel/ReelShare123/",
            "https://www.reddit.com/r/pics/comments/abc123/a_gallery/",
            "https://www.reddit.com/r/pokemon/s/7Gvm2m63a5",
            "https://redd.it/abc123",
            "https://www.tumblr.com/photoblog/123456789/post-title",
            "https://photoblog.tumblr.com/post/123456789/post-title",
            "https://www.threads.com/@example/post/Abc123Def456",
            "https://www.threads.com/share/BAiXMQnHdg/"
        ]
        for rawURL in urls {
            XCTAssertTrue(ShareAttachmentPolicy.isArchivablePostURL(try XCTUnwrap(URL(string: rawURL))), rawURL)
        }
        XCTAssertFalse(ShareAttachmentPolicy.isArchivablePostURL(try XCTUnwrap(URL(string: "https://www.instagram.com/example/"))))
        XCTAssertFalse(ShareAttachmentPolicy.isArchivablePostURL(try XCTUnwrap(URL(string: "https://gofile.io/d/example"))))
    }

    func testTikTokLinksAreArchivablePosts() throws {
        let archivable = [
            "https://www.tiktok.com/t/ZTykvrE6B/",
            "https://vm.tiktok.com/ZMabc123/",
            "https://vt.tiktok.com/ZSabc123/",
            "https://www.tiktok.com/@iwishihadacat/video/7166060211088756010?_r=1&_t=ZT-9A4",
            "https://www.tiktok.com/@someone/photo/7300000000000000000",
            "https://m.tiktok.com/v/7166060211088756010.html"
        ]
        for raw in archivable {
            let url = try XCTUnwrap(URL(string: raw))
            XCTAssertTrue(ShareAttachmentPolicy.isArchivablePostURL(url), raw)
            XCTAssertTrue(TikTokMediaService.isTikTokURL(url), raw)
        }
        for raw in ["https://www.tiktok.com/@iwishihadacat", "https://www.tiktok.com/foryou", "https://www.tiktok.com/"] {
            XCTAssertFalse(ShareAttachmentPolicy.isArchivablePostURL(try XCTUnwrap(URL(string: raw))), raw)
        }
        let video = try XCTUnwrap(URL(string: "https://www.tiktok.com/@a/video/7166060211088756010"))
        XCTAssertEqual(TikTokMediaService.postID(from: video), "7166060211088756010")
        XCTAssertNil(TikTokMediaService.postID(from: try XCTUnwrap(URL(string: "https://www.tiktok.com/t/ZTykvrE6B/"))))
    }

    func testTikTokPageParsesVideoItem() throws {
        let html = """
        <html><body><script id="__UNIVERSAL_DATA_FOR_REHYDRATION__" type="application/json">{"__DEFAULT_SCOPE__":{"webapp.video-detail":{"statusCode":0,"itemInfo":{"itemStruct":{"id":"7166060211088756010","desc":"#stitch with @friend ","createTime":"1668478422","author":{"uniqueId":"iwishihadacat","nickname":"7","avatarLarger":"https://cdn.example/avatar.jpeg"},"video":{"width":576,"height":1024,"playAddr":"https://v16-webapp-prime.us.tiktok.com/video/clean/?a=1","downloadAddr":"https://v16-webapp-prime.us.tiktok.com/video/wm/?a=1","originCover":"https://cdn.example/cover.jpeg","bitrateInfo":[{"PlayAddr":{"UrlList":["https://v16-webapp-prime.us.tiktok.com/video/clean/?a=1","https://v19-webapp-prime.us.tiktok.com/video/clean/?a=1"]}}]}}}}}}</script></body></html>
        """
        let sourceURL = try XCTUnwrap(URL(string: "https://www.tiktok.com/@iwishihadacat/video/7166060211088756010"))
        let post = try XCTUnwrap(TikTokMediaService.parsePageHTML(html, sourceURL: sourceURL))
        XCTAssertEqual(post.postID, "7166060211088756010")
        XCTAssertEqual(post.handle, "iwishihadacat")
        XCTAssertEqual(post.author, "7")
        XCTAssertEqual(post.text, "#stitch with @friend")
        XCTAssertEqual(post.postedAt, Date(timeIntervalSince1970: 1_668_478_422))
        XCTAssertEqual(post.sourceURL, sourceURL)
        XCTAssertEqual(post.media.map(\.kind), [.video])
        XCTAssertEqual(post.media.first?.url.absoluteString, "https://v16-webapp-prime.us.tiktok.com/video/clean/?a=1")
        XCTAssertEqual(post.media.first?.alternateURLs.map(\.absoluteString), [
            "https://v19-webapp-prime.us.tiktok.com/video/clean/?a=1",
            "https://v16-webapp-prime.us.tiktok.com/video/wm/?a=1"
        ])
        XCTAssertEqual(post.media.first?.width, 576)
        XCTAssertEqual(post.socialPost.platform, "TikTok")
        XCTAssertEqual(post.socialPost.authorProfileURL?.absoluteString, "https://www.tiktok.com/@iwishihadacat")
    }

    func testTikTokPageParsesOrderedSlideshow() throws {
        let html = """
        <script id="__UNIVERSAL_DATA_FOR_REHYDRATION__" type="application/json">{"__DEFAULT_SCOPE__":{"webapp.video-detail":{"itemInfo":{"itemStruct":{"id":"7300000000000000000","desc":"trip","author":{"uniqueId":"someone","nickname":""},"imagePost":{"images":[{"imageURL":{"urlList":["https://cdn.example/1.jpeg","https://cdn2.example/1.jpeg"]},"imageWidth":1080,"imageHeight":1440},{"imageURL":{"urlList":["https://cdn.example/2.jpeg"]}}]},"video":{"playAddr":""}}}}}}</script>
        """
        let sourceURL = try XCTUnwrap(URL(string: "https://www.tiktok.com/@someone/video/7300000000000000000"))
        let post = try XCTUnwrap(TikTokMediaService.parsePageHTML(html, sourceURL: sourceURL))
        XCTAssertEqual(post.media.map(\.kind), [.photo, .photo])
        XCTAssertEqual(post.media.map(\.url.absoluteString), ["https://cdn.example/1.jpeg", "https://cdn.example/2.jpeg"])
        XCTAssertEqual(post.media.first?.alternateURLs.map(\.absoluteString), ["https://cdn2.example/1.jpeg"])
        XCTAssertEqual(post.author, "someone")
        XCTAssertEqual(post.sourceURL.absoluteString, "https://www.tiktok.com/@someone/photo/7300000000000000000")
    }

    func testTikTokFallbackParsesTikwmResponse() throws {
        let json = """
        {"code":0,"msg":"success","data":{"id":"7166060211088756010","title":"caption","cover":"https://cdn.example/c.jpeg","play":"https://cdn.example/play.mp4","hdplay":"/video/media/hdplay/7166060211088756010.mp4","wmplay":"https://cdn.example/wm.mp4","create_time":1668478422,"author":{"unique_id":"iwishihadacat","nickname":"7","avatar":"https://cdn.example/a.jpeg"}}}
        """
        let sourceURL = try XCTUnwrap(URL(string: "https://www.tiktok.com/t/ZTykvrE6B/"))
        let post = try XCTUnwrap(TikTokMediaService.parseTikwmJSON(Data(json.utf8), sourceURL: sourceURL))
        XCTAssertEqual(post.media.first?.url.absoluteString, "https://cdn.example/play.mp4")
        XCTAssertEqual(post.media.first?.alternateURLs.map(\.absoluteString), [
            "https://www.tikwm.com/video/media/hdplay/7166060211088756010.mp4",
            "https://cdn.example/wm.mp4"
        ])
        XCTAssertEqual(post.sourceURL.absoluteString, "https://www.tiktok.com/@iwishihadacat/video/7166060211088756010")
        XCTAssertNil(TikTokMediaService.parseTikwmJSON(Data(#"{"code":-1,"msg":"Url parsing is failed!"}"#.utf8), sourceURL: sourceURL))
    }

    func testThreadsMediaParsesEmbeddedPost() throws {
        let html = """
        <html><head><title>Post</title>
        <meta property="og:title" content="&#x200e;Jane Doe&#x200e; (&#064;janedoe) on Threads" />
        </head><body><script type="application/json">
        {"requires_login":false,"code":"en_US","data":{"pk":"123","profile_pic_url":"https://cdn.example/avatar.jpg","username":"janedoe","caption":{"text":"hello \\u00e9\\nworld"},"caption_is_edited":false,"carousel_media":null,"code":"Abc123Def456","image_versions2":{"candidates":[{"height":1920,"url":"https://cdn.example/cover.jpg?stp=\\u00253D","width":1080},{"height":640,"url":"https://cdn.example/cover-small.jpg","width":360}]},"video_versions":[{"type":101,"url":"https://cdn.example/clip.mp4","width":1080,"height":1920}],"taken_at":1789144814}}
        </script></body></html>
        """
        let sourceURL = try XCTUnwrap(URL(string: "https://www.threads.com/@janedoe/post/Abc123Def456"))
        let post = try XCTUnwrap(ThreadsMediaService.parseHTML(html, sourceURL: sourceURL))
        XCTAssertEqual(post.postID, "Abc123Def456")
        XCTAssertEqual(post.handle, "janedoe")
        XCTAssertEqual(post.author, "Jane Doe")
        XCTAssertEqual(post.text, "hello é\nworld")
        XCTAssertEqual(post.postedAt, Date(timeIntervalSince1970: 1_789_144_814))
        XCTAssertEqual(post.sourceURL, sourceURL)
        XCTAssertEqual(post.media.map(\.kind), [.video])
        XCTAssertEqual(post.media.first?.url.absoluteString, "https://cdn.example/clip.mp4")
        XCTAssertEqual(post.media.first?.thumbnailURL?.absoluteString, "https://cdn.example/cover.jpg?stp=%3D")
        XCTAssertEqual(post.authorAvatarURL?.absoluteString, "https://cdn.example/avatar.jpg")
    }

    func testThreadsMediaParsesOrderedCarouselImages() throws {
        let html = """
        <script type="application/json">
        {"username":"janedoe","caption":{"text":"two photos"},"carousel_media":[{"image_versions2":{"candidates":[{"height":100,"url":"https://cdn.example/one.jpg","width":100}]}},{"image_versions2":{"candidates":[{"height":100,"url":"https://cdn.example/two.jpg","width":100}]}}],"code":"Abc123Def456","taken_at":1789144814}
        </script>
        """
        let post = try XCTUnwrap(ThreadsMediaService.parseHTML(
            html,
            sourceURL: try XCTUnwrap(URL(string: "https://www.threads.com/share/BAiXMQnHdg/"))
        ))
        XCTAssertEqual(post.media.map { $0.url.lastPathComponent }, ["one.jpg", "two.jpg"])
        XCTAssertEqual(post.text, "two photos")
    }

    func testInstagramHighlightShareLinksDecodeHighlightID() throws {
        let shareURL = try XCTUnwrap(URL(string: "https://www.instagram.com/s/aGlnaGxpZ2h0OjE3OTgwOTI1MjE5Mzg3Mjg1?stkn=dTh0MWQweW5vamJo"))
        XCTAssertTrue(ShareAttachmentPolicy.isArchivablePostURL(shareURL))
        XCTAssertEqual(InstagramMediaService.highlightID(from: shareURL), "highlight:17980925219387285")
        let canonicalURL = try XCTUnwrap(URL(string: "https://www.instagram.com/stories/highlights/17980925219387285/"))
        XCTAssertEqual(InstagramMediaService.highlightID(from: canonicalURL), "highlight:17980925219387285")
        XCTAssertNil(InstagramMediaService.highlightID(from: try XCTUnwrap(URL(string: "https://www.instagram.com/p/Abc123/"))))
    }

    func testInstagramHighlightReelsMediaParsesOrderedStoryMedia() throws {
        let json = """
        {
          "reels": {
            "highlight:17980925219387285": {
              "id": "highlight:17980925219387285",
              "title": "Trip",
              "latest_reel_media": 1695654241,
              "user": {"username": "ll0som_samoyed", "profile_pic_url": "https://cdninstagram.example/avatar.jpg"},
              "items": [
                {"media_type": 1, "image_versions2": {"candidates": [{"url": "https://cdninstagram.example/photo.jpg", "width": 1080, "height": 1920}]}},
                {"media_type": 2, "video_versions": [{"url": "https://cdninstagram.example/clip.mp4", "width": 1080, "height": 1920}], "image_versions2": {"candidates": [{"url": "https://cdninstagram.example/clip-poster.jpg", "width": 1080, "height": 1920}]}}
              ]
            }
          },
          "status": "ok"
        }
        """
        let media = try XCTUnwrap(InstagramMediaService.parseReelsMediaResponse(
            Data(json.utf8),
            sourceURL: try XCTUnwrap(URL(string: "https://www.instagram.com/stories/highlights/17980925219387285/"))
        ))
        XCTAssertEqual(media.postID, "17980925219387285")
        XCTAssertEqual(media.author, "ll0som_samoyed")
        XCTAssertEqual(media.caption, "Trip")
        XCTAssertEqual(media.media.map(\.kind), [.photo, .video])
        XCTAssertEqual(media.media.map { $0.url.absoluteString }, [
            "https://cdninstagram.example/photo.jpg",
            "https://cdninstagram.example/clip.mp4"
        ])
    }

    func testInstagramLinkClassifierCoversEveryShareSurface() throws {
        func kind(_ raw: String) -> InstagramLinkKind {
            InstagramMediaService.link(from: URL(string: raw)!).kind
        }

        XCTAssertEqual(kind("https://www.instagram.com/p/Carousel123/?igsh=test"), .post(shortcode: "Carousel123"))
        XCTAssertEqual(kind("https://www.instagram.com/reel/DcHgDGvsBB9/"), .post(shortcode: "DcHgDGvsBB9"))
        XCTAssertEqual(kind("https://www.instagram.com/reels/DcHgDGvsBB9/"), .post(shortcode: "DcHgDGvsBB9"))
        XCTAssertEqual(kind("https://www.instagram.com/tv/Abc123/"), .post(shortcode: "Abc123"))
        XCTAssertEqual(kind("https://www.instagram.com/share/reel/BAiXMQnHdg/"), .shareToken("BAiXMQnHdg"))
        XCTAssertEqual(
            kind("https://www.instagram.com/stories/ll0som_samoyed/3183740529338670063/?igsh=x"),
            .story(username: "ll0som_samoyed", mediaID: "3183740529338670063")
        )
        XCTAssertEqual(
            kind("https://www.instagram.com/stories/highlights/17980925219387285/"),
            .highlight(reelID: "highlight:17980925219387285")
        )
        XCTAssertEqual(
            kind("https://www.instagram.com/s/aGlnaGxpZ2h0OjE3OTgwOTI1MjE5Mzg3Mjg1"),
            .highlight(reelID: "highlight:17980925219387285")
        )
        XCTAssertEqual(
            kind("https://www.instagram.com/s/c3Rvcnk6NTk0NjQwNTk0MjozMTgzNzQwNTI5MzM4NjcwMDYz"),
            .story(username: "5946405942", mediaID: "3183740529338670063")
        )
        XCTAssertEqual(kind("https://www.instagram.com/adamfuhrer/"), .profile(username: "adamfuhrer"))
        XCTAssertEqual(kind("https://www.instagram.com/reels/audio/1794567890/"), .unsupported)
        XCTAssertEqual(kind("https://www.instagram.com/explore/tags/samoyed/"), .unsupported)
        XCTAssertEqual(kind("https://www.instagram.com/stories/ll0som_samoyed/"), .unsupported)

        // Tracking parameters never change which post is addressed.
        let tracked = InstagramMediaService.canonicalRequestURL(
            try XCTUnwrap(URL(string: "https://www.instagram.com/p/Carousel123/?igsh=test&img_index=2"))
        )
        XCTAssertEqual(tracked.absoluteString, "https://www.instagram.com/p/Carousel123/")
        let sharedStory = InstagramMediaService.canonicalRequestURL(
            try XCTUnwrap(URL(string: "https://www.instagram.com/s/aGlnaGxpZ2h0OjE3OTA0Nzc0MTA4MTkyOTc4?story_media_id=3670243527834196827&stkn=tracking"))
        )
        XCTAssertEqual(
            sharedStory.absoluteString,
            "https://www.instagram.com/s/aGlnaGxpZ2h0OjE3OTA0Nzc0MTA4MTkyOTc4?story_media_id=3670243527834196827"
        )
        XCTAssertFalse(ShareAttachmentPolicy.isArchivablePostURL(
            try XCTUnwrap(URL(string: "https://www.instagram.com/reels/audio/1794567890/"))
        ))
    }

    func testInstagramMediaIdentityConversionRoundTrips() throws {
        // Shortcodes are base64url encodings of the numeric media id, which is
        // what lets a story PK resolve through the post queries.
        XCTAssertEqual(InstagramMediaService.shortcode(fromMediaID: "3965278947812315261"), "DcHgDGvsBB9")
        XCTAssertEqual(InstagramMediaService.shortcode(fromMediaID: "3183740529338670063"), "Cwu6ySsPtvv")
        XCTAssertEqual(InstagramMediaService.shortcode(fromMediaID: "3512825792088534654"), "DDAEHI3RG5-")
        XCTAssertNil(InstagramMediaService.shortcode(fromMediaID: "not-a-number"))

        let storyURL = try XCTUnwrap(URL(string: "https://www.instagram.com/stories/ll0som_samoyed/3183740529338670063/"))
        XCTAssertEqual(InstagramMediaService.queryMediaID(from: storyURL), "3183740529338670063")
        XCTAssertEqual(InstagramMediaService.postIdentifier(from: storyURL), "3183740529338670063")
        XCTAssertNil(InstagramMediaService.storyMediaID(from: try XCTUnwrap(
            URL(string: "https://www.instagram.com/stories/highlights/17980925219387285/")
        )))

        let postURL = try XCTUnwrap(URL(string: "https://www.instagram.com/reel/DcHgDGvsBB9/?igsh=test"))
        XCTAssertEqual(InstagramMediaService.queryMediaID(from: postURL), "3965278947812315261")
    }

    func testInstagramStoryResponseParsesGatedStoryMedia() throws {
        let json = #"""
        {
          "data": {
            "xig_polaris_media": {
              "__typename": "XIGPolarisImageMedia",
              "pk": "3183740529338670063",
              "code": "Cwu6ySsPtvv",
              "gating_ruling": null,
              "if_not_gated_logged_out": {
                "__typename": "XIGPolarisImageMedia",
                "media_type": 1,
                "taken_at": 1693751466,
                "original_width": 1080,
                "original_height": 1920,
                "user": {"username": "ll0som_samoyed", "profile_pic_url": "https://cdninstagram.example/avatar.jpg"},
                "image_versions2": {"candidates": [
                  {"url": "https://scontent.example/photo-1080.jpg", "width": 1080, "height": 1920},
                  {"url": "https://scontent.example/photo-640.jpg", "width": 640, "height": 1136}
                ]}
              }
            }
          }
        }
        """#
        let sourceURL = try XCTUnwrap(URL(string: "https://www.instagram.com/stories/ll0som_samoyed/3183740529338670063/"))

        let post = try XCTUnwrap(InstagramMediaService.parseGraphQLResponse(Data(json.utf8), sourceURL: sourceURL))

        XCTAssertEqual(post.postID, "3183740529338670063")
        XCTAssertEqual(post.author, "ll0som_samoyed")
        XCTAssertEqual(post.postedAt, Date(timeIntervalSince1970: 1_693_751_466))
        XCTAssertEqual(post.media.map(\.kind), [.photo])
        XCTAssertEqual(post.media.first?.url.absoluteString, "https://scontent.example/photo-1080.jpg")
        XCTAssertEqual(post.media.first?.alternateURLs.map(\.absoluteString), ["https://scontent.example/photo-640.jpg"])
        XCTAssertTrue(post.isComplete)
    }

    func testInstagramGatedResponseFindsNestedMedia() throws {
        let json = #"""
        {
          "data": {
            "xig_polaris_media": {
              "__typename": "XIGPolarisAgeRestrictedMedia",
              "pk": "3965278947812315261",
              "code": "DcHgDGvsBB9",
              "gating_ruling": "AGE_RESTRICTED",
              "media": {
                "media_type": 2,
                "taken_at": 1785754304,
                "user": {"username": "roommaker"},
                "caption": {"text": "Age restricted reel"},
                "image_versions2": {"candidates": [{"url": "https://cdninstagram.example/poster.jpg", "width": 720, "height": 1280}]},
                "video_versions": [{"url": "https://cdninstagram.example/reel.mp4", "width": 720, "height": 1280}]
              }
            }
          }
        }
        """#
        let sourceURL = try XCTUnwrap(URL(string: "https://www.instagram.com/reel/DcHgDGvsBB9/"))

        let post = try XCTUnwrap(InstagramMediaService.parseGraphQLResponse(Data(json.utf8), sourceURL: sourceURL))

        XCTAssertEqual(post.author, "roommaker")
        XCTAssertEqual(post.caption, "Age restricted reel")
        XCTAssertEqual(post.media.map(\.kind), [.video])
        XCTAssertEqual(post.media.first?.url.absoluteString, "https://cdninstagram.example/reel.mp4")
        XCTAssertEqual(post.media.first?.thumbnailURL?.absoluteString, "https://cdninstagram.example/poster.jpg")
    }

    func testInstagramCarouselSlideCountMismatchMarksPartialResult() throws {
        func payload(childCount: Int, advertised: Int) -> Data {
            let children = (0..<childCount).map { index in
                #"{"media_type": 1, "image_versions2": {"candidates": [{"url": "https://cdninstagram.example/slide\#(index).jpg", "width": 1080, "height": 1350}]}}"#
            }.joined(separator: ",")
            let json = #"""
            {"data": {"xdt_api__v1__media__shortcode__web_info": {"items": [{
              "code": "DDAEHI3RG5-",
              "pk": "3512825792088534654",
              "media_type": 8,
              "carousel_media_count": \#(advertised),
              "user": {"username": "roommaker"},
              "caption": {"text": "eight slides"},
              "carousel_media": [\#(children)]
            }]}}}
            """#
            return Data(json.utf8)
        }
        let sourceURL = try XCTUnwrap(URL(string: "https://www.instagram.com/p/DDAEHI3RG5-/"))

        let truncated = try XCTUnwrap(InstagramMediaService.parsePolarisPostResponse(payload(childCount: 2, advertised: 8), sourceURL: sourceURL))
        XCTAssertEqual(truncated.media.count, 2)
        XCTAssertFalse(truncated.isComplete)
        XCTAssertTrue(truncated.hasImages)

        let whole = try XCTUnwrap(InstagramMediaService.parsePolarisPostResponse(payload(childCount: 2, advertised: 2), sourceURL: sourceURL))
        XCTAssertEqual(whole.media.count, 2)
        XCTAssertTrue(whole.isComplete)
    }

    func testInstagramReelsMediaResolvesLegacyArrayShapeAndHighlightCover() throws {
        let json = #"""
        {
          "status": "ok",
          "reels_media": [
            {
              "id": "highlight:17980925219387285",
              "title": "Trip",
              "latest_reel_media": 1695654241,
              "cover_media": {"cropped_image_version": {"url": "https://cdninstagram.example/cover.jpg", "width": 640, "height": 640}},
              "user": {"username": "ll0som_samoyed"},
              "items": [
                {"media_type": 2, "pk": "3185221453909665758", "video_versions": [
                  {"url": "https://cdninstagram.example/clip-1080.mp4", "width": 1080, "height": 1920},
                  {"url": "https://cdninstagram.example/clip-720.mp4", "width": 720, "height": 1280}
                ]},
                {"media_type": 1, "pk": "3183740529338670063", "image_versions2": {"candidates": [
                  {"url": "https://cdninstagram.example/photo.jpg", "width": 1080, "height": 1920}
                ]}}
              ]
            }
          ]
        }
        """#
        let sourceURL = try XCTUnwrap(URL(string: "https://www.instagram.com/stories/highlights/17980925219387285/"))

        let highlight = try XCTUnwrap(InstagramMediaService.parseReelsMediaResponse(
            Data(json.utf8),
            reelID: "highlight:17980925219387285",
            sourceURL: sourceURL
        ))
        XCTAssertEqual(highlight.postID, "17980925219387285")
        XCTAssertEqual(highlight.author, "ll0som_samoyed")
        XCTAssertEqual(highlight.media.map(\.kind), [.video, .photo])
        // A withheld poster falls back to the highlight's own cover art.
        XCTAssertEqual(highlight.media.first?.thumbnailURL?.absoluteString, "https://cdninstagram.example/cover.jpg")
        XCTAssertEqual(highlight.media.first?.alternateURLs.map(\.absoluteString), ["https://cdninstagram.example/clip-720.mp4"])
        XCTAssertTrue(highlight.isComplete)

        // A story link names one media inside the reel, not the whole set.
        let single = try XCTUnwrap(InstagramMediaService.parseReelsMediaResponse(
            Data(json.utf8),
            reelID: "highlight:17980925219387285",
            matchID: "3183740529338670063",
            sourceURL: sourceURL
        ))
        XCTAssertEqual(single.postID, "3183740529338670063")
        XCTAssertEqual(single.media.map(\.kind), [.photo])
        XCTAssertEqual(single.media.first?.url.absoluteString, "https://cdninstagram.example/photo.jpg")

        // A story expires before the highlight that holds it does, so a share
        // link can name an id the reel no longer carries; that falls back to
        // the highlight instead of failing the whole retry.
        let missingStory = try XCTUnwrap(InstagramMediaService.parseReelsMediaResponse(
            Data(json.utf8),
            reelID: "highlight:17980925219387285",
            matchID: "999",
            sourceURL: sourceURL
        ))
        XCTAssertEqual(missingStory.media.count, 2)
        XCTAssertTrue(missingStory.caption.contains("no longer in this highlight"))

        // A plain story link has no highlight to fall back on and still fails.
        XCTAssertNil(InstagramMediaService.parseReelsMediaResponse(
            Data(json.utf8),
            reelID: "user:5946405942",
            matchID: "999",
            sourceURL: try XCTUnwrap(URL(string: "https://www.instagram.com/stories/ll0som_samoyed/3183740529338670063/"))
        ))
    }

    func testInstagramHighlightShareCarriesTheSharedStoryID() throws {
        // The share sheet points at the highlight and names the story it opened.
        let storyShare = try XCTUnwrap(URL(string:
            "https://www.instagram.com/s/aGlnaGxpZ2h0OjE3OTA0Nzc0MTA4MTkyOTc4?story_media_id=3670243527834196827&stkn=Ym91MGhidWk0MTFy"
        ))
        let link = InstagramMediaService.link(from: storyShare)
        XCTAssertEqual(link.kind, .highlight(reelID: "highlight:17904774108192978"))
        XCTAssertEqual(link.storyMediaID, "3670243527834196827")

        let highlightShare = try XCTUnwrap(URL(string:
            "https://www.instagram.com/s/aGlnaGxpZ2h0OjE3OTA0Nzc0MTA4MTkyOTc4?stkn=Ym91MGhidWk0MTFy"
        ))
        XCTAssertEqual(InstagramMediaService.link(from: highlightShare).kind, .highlight(reelID: "highlight:17904774108192978"))
        XCTAssertNil(InstagramMediaService.link(from: highlightShare).storyMediaID)

        let storyPage = try XCTUnwrap(URL(string:
            "https://www.instagram.com/stories/highlights/17904774108192978/?story_media_id=3670243527834196827"
        ))
        XCTAssertEqual(InstagramMediaService.link(from: storyPage).storyMediaID, "3670243527834196827")
    }

    func testInstagramHighlightReelKeepsNewestStoriesWithinBudget() throws {
        let items = (0..<30).map { index in
            #"{"media_type": 1, "pk": "\#(3183740529338670063 + index)", "image_versions2": {"candidates": [{"url": "https://cdninstagram.example/story-\#(index).jpg", "width": 1080, "height": 1920}]}}"#
        }.joined(separator: ",")
        let json = #"""
        {
          "status": "ok",
          "reels": {
            "highlight:17904774108192978": {
              "id": "highlight:17904774108192978",
              "title": "Ethel",
              "reel_type": "highlight_reel",
              "user": {"username": "slspropertiesinc"},
              "items": [\#(items)]
            }
          }
        }
        """#
        let sourceURL = try XCTUnwrap(URL(string:
            "https://www.instagram.com/s/aGlnaGxpZ2h0OjE3OTA0Nzc0MTA4MTkyOTc4?stkn=Ym91MGhidWk0MTFy"
        ))

        let highlight = try XCTUnwrap(InstagramMediaService.parseReelsMediaResponse(Data(json.utf8), sourceURL: sourceURL))
        let budget = InstagramMediaService.highlightArchiveBudget
        XCTAssertEqual(highlight.media.count, budget)
        // Reels arrive oldest first, so the tail — the newest stories — is kept.
        XCTAssertEqual(highlight.media.last?.url.absoluteString, "https://cdninstagram.example/story-29.jpg")
        XCTAssertEqual(highlight.media.first?.url.absoluteString, "https://cdninstagram.example/story-\(30 - budget).jpg")
        XCTAssertTrue(highlight.caption.contains("Ethel"))
        XCTAssertTrue(highlight.caption.contains("newest \(budget) of 30 stories"))
    }

    func testInstagramSharedStoryResolvesToOneStoryInsideTheHighlight() throws {
        let items = (0..<30).map { index in
            #"{"media_type": 1, "pk": "\#(3183740529338670063 + index)", "image_versions2": {"candidates": [{"url": "https://cdninstagram.example/story-\#(index).jpg", "width": 1080, "height": 1920}]}}"#
        }.joined(separator: ",")
        let json = #"""
        {
          "status": "ok",
          "reels": {
            "highlight:17904774108192978": {
              "id": "highlight:17904774108192978",
              "title": "Ethel",
              "user": {"username": "slspropertiesinc"},
              "items": [\#(items)]
            }
          }
        }
        """#
        let sourceURL = try XCTUnwrap(URL(string:
            "https://www.instagram.com/s/aGlnaGxpZ2h0OjE3OTA0Nzc0MTA4MTkyOTc4?story_media_id=3183740529338670063&stkn=Ym91MGhidWk0MTFy"
        ))
        let sharedStoryID = try XCTUnwrap(InstagramMediaService.link(from: sourceURL).storyMediaID)

        let story = try XCTUnwrap(InstagramMediaService.parseReelsMediaResponse(
            Data(json.utf8),
            reelID: "highlight:17904774108192978",
            matchID: sharedStoryID,
            sourceURL: sourceURL
        ))

        XCTAssertEqual(story.postID, sharedStoryID)
        XCTAssertEqual(story.media.count, 1)
        XCTAssertEqual(story.media.first?.url.absoluteString, "https://cdninstagram.example/story-0.jpg")
        XCTAssertEqual(story.caption, "Ethel")
        XCTAssertEqual(story.author, "slspropertiesinc")
    }

    func testInstagramUnavailabilityReasonsNameTheRealBlocker() throws {
        // Instagram answers oEmbed for posts its media routes refuse to serve,
        // and the payload names the reason.
        let geoblocked = Data(#"""
        {"message":"geoblock_required","gating_type":"unappealable","title":"This content isn't available to everyone"}
        """#.utf8)
        XCTAssertEqual(
            InstagramMediaService.unavailabilityReason(fromOEmbed: geoblocked, statusCode: 400),
            "is restricting this post by region or age, so it can’t be downloaded while logged out."
        )

        let deleted = Data(#"{"message":"No Media Match"}"#.utf8)
        XCTAssertEqual(
            InstagramMediaService.unavailabilityReason(fromOEmbed: deleted, statusCode: 404),
            "no longer has this post; it was deleted or made private."
        )

        let throttled = Data(#"{"message":"Please wait a few minutes before you try again."}"#.utf8)
        XCTAssertEqual(
            InstagramMediaService.unavailabilityReason(fromOEmbed: throttled, statusCode: 429),
            "is rate limiting Context right now. Try again in a few minutes."
        )

        // A healthy oEmbed answer with no downloadable media is the logged-out
        // wall, not a deleted post.
        let previewOnly = Data(#"{"version":"1.0","title":"proximity spheres","thumbnail_url":"https://scontent.cdninstagram.com/poster.jpg"}"#.utf8)
        let reason = try XCTUnwrap(InstagramMediaService.unavailabilityReason(fromOEmbed: previewOnly, statusCode: 200))
        XCTAssertTrue(reason.contains("stopped publishing"))

        // Anything unclassified keeps the original wording.
        XCTAssertNil(InstagramMediaService.unavailabilityReason(
            fromOEmbed: Data(#"{"message":"something new"}"#.utf8),
            statusCode: 500
        ))
    }

    func testInstagramUnavailableAndLoginWallPagesAreRejected() throws {
        let loginWall = #"""
        <html><head><title>Login • Instagram</title>
        <meta property="og:image" content="https://scontent.cdninstagram.com/v/t51/logo.jpg">
        </head><body>Log in to Instagram</body></html>
        """#
        XCTAssertNil(InstagramMediaService.parseHTML(
            loginWall,
            sourceURL: try XCTUnwrap(URL(string: "https://www.instagram.com/stories/expireduser/123456789/"))
        ))
        XCTAssertTrue(InstagramMediaService.isUnavailablePage(loginWall))

        let removed = "<html><body><h2>Sorry, this page isn't available.</h2></body></html>"
        XCTAssertNil(InstagramMediaService.parseHTML(
            removed,
            sourceURL: try XCTUnwrap(URL(string: "https://www.instagram.com/p/Deleted123/"))
        ))
    }

    func testSharePolicyFindsRedditURLInsideShareSheetText() throws {
        let sharedText = "Psyduck free of their headache\nhttps://www.reddit.com/r/pokemon/s/MjehwNI8Fh"
        let url = try XCTUnwrap(ShareAttachmentPolicy.firstWebURL(in: sharedText))

        XCTAssertEqual(url.absoluteString, "https://www.reddit.com/r/pokemon/s/MjehwNI8Fh")
        XCTAssertTrue(ShareAttachmentPolicy.isArchivablePostURL(url))
    }

    func testSharePolicyPrefersRedditPostOverItsPreviewImageURL() throws {
        let sharedText = """
        https://www.reddit.com/media?url=https%3A%2F%2Fpreview.redd.it%2Fphoto.jpg
        https://www.reddit.com/r/pokemon/s/MjehwNI8Fh
        """

        let url = try XCTUnwrap(ShareAttachmentPolicy.firstWebURL(in: sharedText))

        XCTAssertEqual(url.absoluteString, "https://www.reddit.com/r/pokemon/s/MjehwNI8Fh")
        XCTAssertTrue(ShareAttachmentPolicy.isArchivablePostURL(url))
    }

    func testSharePolicyUsesRedditProviderHintOverEmbeddedXShareLink() throws {
        let xShareURL = try XCTUnwrap(URL(string: "https://x.com/example/status/123456789"))
        let redditURL = try XCTUnwrap(URL(string: "https://www.reddit.com/r/pokemon/s/MjehwNI8Fh"))

        let selected = ShareAttachmentPolicy.preferredWebURL(
            from: [xShareURL, redditURL],
            sourceHint: "www.reddit.jpeg"
        )

        XCTAssertEqual(selected, redditURL)
    }

    func testSharePolicyPrefersDirectInstagramPostOverMetadataShareLinks() throws {
        let xShareURL = try XCTUnwrap(URL(string: "https://x.com/example/status/123456789"))
        let instagramURL = try XCTUnwrap(URL(string: "https://www.instagram.com/p/Carousel123/"))
        let previewURL = try XCTUnwrap(URL(string: "https://cdninstagram.com/preview.jpg"))

        let selected = ShareAttachmentPolicy.preferredSharedPostURL(
            directURLs: [previewURL, instagramURL],
            metadataURLs: [xShareURL],
            sourceHint: "com.instagram.share"
        )

        XCTAssertEqual(selected, instagramURL)
    }

    func testSharePolicyUsesTumblrProviderHintOverPreviewLinks() throws {
        let tumblrURL = try XCTUnwrap(URL(string: "https://www.tumblr.com/photoblog/123456789/post-title"))
        let imageURL = try XCTUnwrap(URL(string: "https://64.media.tumblr.com/preview.jpg"))

        let selected = ShareAttachmentPolicy.preferredSharedPostURL(
            directURLs: [imageURL, tumblrURL],
            metadataURLs: [],
            sourceHint: "com.tumblr.share"
        )

        XCTAssertEqual(selected, tumblrURL)
    }

    func testFXTwitterParserPreservesOrderedMultiImagePost() throws {
        let json = #"""
        {
          "tweet": {
            "url": "https://x.com/3Dcgrooms/status/2084230730755002839",
            "text": "IKEAのこのラックで空間仕切ってゴリゴリ集中ゾーン作るの良いな…",
            "created_timestamp": 1785754304,
            "author": {
              "name": "CGルームズ",
              "screen_name": "3Dcgrooms",
              "avatar_url": "https://pbs.twimg.com/profile_images/avatar.jpg"
            },
            "media": {
              "all": [
                {
                  "type": "photo",
                  "url": "https://pbs.twimg.com/media/first.jpg?name=orig",
                  "width": 1600,
                  "height": 2000
                },
                {
                  "type": "photo",
                  "url": "https://pbs.twimg.com/media/second.jpg?name=orig",
                  "width": 1600,
                  "height": 2000
                }
              ],
              "photos": [
                {"type": "photo", "url": "https://pbs.twimg.com/media/first.jpg?name=orig"}
              ]
            }
          }
        }
        """#

        let metadata = try XCTUnwrap(TweetMetadataService.parseFXTwitterResponse(Data(json.utf8)))

        XCTAssertEqual(metadata.author, "CGルームズ")
        XCTAssertEqual(metadata.handle, "3Dcgrooms")
        XCTAssertEqual(metadata.displayTitle, "CGルームズ (@3Dcgrooms)")
        XCTAssertEqual(metadata.media.map(\.kind), [.photo, .photo])
        XCTAssertEqual(
            metadata.media.map(\.url.absoluteString),
            [
                "https://pbs.twimg.com/media/first.jpg?name=orig",
                "https://pbs.twimg.com/media/second.jpg?name=orig"
            ]
        )
        XCTAssertEqual(metadata.photoURLs.count, 2)
        XCTAssertEqual(metadata.postedAt, Date(timeIntervalSince1970: 1_785_754_304))
    }

    func testVXTwitterParserKeepsVideoRenditionAuthorAndPoster() throws {
        let json = #"""
        {
          "tweetID": "1879244588021584316",
          "text": "Liftoff!",
          "user_name": "SpaceX",
          "user_screen_name": "SpaceX",
          "user_profile_image_url": "https://pbs.twimg.com/profile_images/avatar.jpg",
          "date_epoch": 1736881799,
          "tweetURL": "https://twitter.com/SpaceX/status/1879244588021584316",
          "hasMedia": true,
          "mediaURLs": ["https://video.twimg.com/amplify_video/1879244482757201920/vid/avc1/1920x1080/X8QTgKn3eRaiCV-X.mp4"],
          "media_extended": [
            {
              "type": "video",
              "url": "https://video.twimg.com/amplify_video/1879244482757201920/vid/avc1/1920x1080/X8QTgKn3eRaiCV-X.mp4",
              "thumbnail_url": "https://pbs.twimg.com/amplify_video_thumb/1879244482757201920/img/SEup6s0OXNlWcP_o.jpg",
              "size": {"width": 1920, "height": 1080}
            }
          ]
        }
        """#

        let metadata = try XCTUnwrap(TweetMetadataService.parseVXTwitterResponse(Data(json.utf8)))

        XCTAssertEqual(metadata.author, "SpaceX")
        XCTAssertEqual(metadata.handle, "SpaceX")
        XCTAssertEqual(metadata.text, "Liftoff!")
        XCTAssertEqual(metadata.media.map(\.kind), [.video])
        XCTAssertEqual(metadata.videoURLs.count, 1)
        XCTAssertEqual(metadata.media.first?.width, 1920)
        XCTAssertEqual(
            metadata.media.first?.thumbnailURL?.absoluteString,
            "https://pbs.twimg.com/amplify_video_thumb/1879244482757201920/img/SEup6s0OXNlWcP_o.jpg"
        )
        XCTAssertEqual(metadata.postedAt, Date(timeIntervalSince1970: 1_736_881_799))
    }

    func testSyndicationParserPicksHighestBitrateRendition() throws {
        let json = #"""
        {
          "__typename": "Tweet",
          "id_str": "1879244588021584316",
          "text": "Liftoff!",
          "created_at": "2025-01-14T19:09:59.000Z",
          "user": {
            "name": "SpaceX",
            "screen_name": "SpaceX",
            "profile_image_url_https": "https://pbs.twimg.com/profile_images/avatar.jpg"
          },
          "mediaDetails": [
            {
              "type": "video",
              "media_url_https": "https://pbs.twimg.com/amplify_video_thumb/1879244482757201920/img/SEup6s0OXNlWcP_o.jpg",
              "original_info": {"width": 1920, "height": 1080},
              "video_info": {
                "duration_millis": 15970,
                "variants": [
                  {"content_type": "application/x-mpegURL", "url": "https://video.twimg.com/amplify_video/1879244482757201920/pl/ZnJZd4YI1.m3u8"},
                  {"bitrate": 288000, "content_type": "video/mp4", "url": "https://video.twimg.com/amplify_video/1879244482757201920/vid/avc1/480x270/low.mp4"},
                  {"bitrate": 2176000, "content_type": "video/mp4", "url": "https://video.twimg.com/amplify_video/1879244482757201920/vid/avc1/1280x720/high.mp4"}
                ]
              }
            }
          ]
        }
        """#

        let metadata = try XCTUnwrap(TweetMetadataService.parseSyndicationResponse(Data(json.utf8)))

        XCTAssertEqual(metadata.author, "SpaceX")
        XCTAssertEqual(metadata.handle, "SpaceX")
        XCTAssertEqual(metadata.media.map(\.kind), [.video])
        XCTAssertEqual(
            metadata.videoURLs.map(\.absoluteString),
            ["https://video.twimg.com/amplify_video/1879244482757201920/vid/avc1/1280x720/high.mp4"]
        )
        XCTAssertEqual(metadata.sourceURL?.absoluteString, "https://x.com/SpaceX/status/1879244588021584316")
        XCTAssertEqual(metadata.postedAt, Date(timeIntervalSince1970: 1_736_881_799))
    }

    func testSyndicationParserSkipsHLSOnlyVideoWithoutDroppingPoster() throws {
        let json = #"""
        {
          "__typename": "Tweet",
          "id_str": "1879244588021584316",
          "text": "Liftoff!",
          "user": {"name": "SpaceX", "screen_name": "SpaceX"},
          "mediaDetails": [
            {
              "type": "video",
              "media_url_https": "https://pbs.twimg.com/amplify_video_thumb/1879244482757201920/img/SEup6s0OXNlWcP_o.jpg",
              "video_info": {
                "variants": [
                  {"content_type": "application/x-mpegURL", "url": "https://video.twimg.com/amplify_video/1879244482757201920/pl/ZnJZd4YI1.m3u8"}
                ]
              }
            }
          ]
        }
        """#

        let metadata = try XCTUnwrap(TweetMetadataService.parseSyndicationResponse(Data(json.utf8)))

        XCTAssertEqual(metadata.media.map(\.kind), [.photo])
        XCTAssertEqual(metadata.photoURLs.count, 1)
    }

    func testPolarisPostQueryParserNormalizesReelVideoAndCaption() throws {
        let json = #"""
        {
          "data": {
            "xdt_api__v1__media__shortcode__web_info": {
              "items": [
                {
                  "code": "DcHgDGvsBB9",
                  "pk": 3965278947812315261,
                  "media_type": 2,
                  "taken_at": 1786918176,
                  "caption": {"text": "proximity spheres"},
                  "user": {
                    "pk": 1234567,
                    "username": "adamfuhrer",
                    "profile_pic_url": "https://scontent.cdninstagram.com/avatar.jpg"
                  },
                  "image_versions2": {
                    "candidates": [
                      {"width": 640, "height": 1136, "url": "https://scontent.cdninstagram.com/poster_small.jpg"},
                      {"width": 1080, "height": 1920, "url": "https://scontent.cdninstagram.com/poster_large.jpg"}
                    ]
                  },
                  "video_versions": [
                    {"width": 720, "height": 1280, "url": "https://scontent.cdninstagram.com/reel_720.mp4"},
                    {"width": 1080, "height": 1920, "url": "https://scontent.cdninstagram.com/reel_1080.mp4"}
                  ]
                }
              ]
            }
          }
        }
        """#

        let sourceURL = try XCTUnwrap(URL(string: "https://www.instagram.com/reel/DcHgDGvsBB9/"))
        let media = try XCTUnwrap(InstagramMediaService.parsePolarisPostResponse(Data(json.utf8), sourceURL: sourceURL))

        XCTAssertEqual(media.postID, "DcHgDGvsBB9")
        XCTAssertEqual(media.author, "adamfuhrer")
        XCTAssertEqual(media.caption, "proximity spheres")
        XCTAssertEqual(media.postedAt, Date(timeIntervalSince1970: 1_786_918_176))
        XCTAssertEqual(media.media.map(\.kind), [.video])
        XCTAssertEqual(media.videoURLs.first?.absoluteString, "https://scontent.cdninstagram.com/reel_1080.mp4")
        XCTAssertEqual(media.media.first?.thumbnailURL?.absoluteString, "https://scontent.cdninstagram.com/poster_large.jpg")
        XCTAssertTrue(InstagramMediaService.satisfiesMediaRequirement(media, for: sourceURL, requiresVideo: true))
    }

    func testPolarisPostQueryParserKeepsCarouselOrder() throws {
        let json = #"""
        {
          "data": {
            "xdt_api__v1__media__shortcode__web_info": {
              "items": [
                {
                  "code": "DAphE1Lz83r",
                  "media_type": 8,
                  "taken_at": 1727929954,
                  "caption": {"text": "New Arrival"},
                  "user": {"username": "article_oneness"},
                  "carousel_media": [
                    {
                      "media_type": 1,
                      "image_versions2": {"candidates": [{"width": 1080, "height": 1350, "url": "https://scontent.cdninstagram.com/slide_one.jpg"}]}
                    },
                    {
                      "media_type": 2,
                      "image_versions2": {"candidates": [{"width": 1080, "height": 1920, "url": "https://scontent.cdninstagram.com/slide_two_poster.jpg"}]},
                      "video_versions": [{"width": 1080, "height": 1920, "url": "https://scontent.cdninstagram.com/slide_two.mp4"}]
                    }
                  ]
                }
              ]
            }
          }
        }
        """#

        let sourceURL = try XCTUnwrap(URL(string: "https://www.instagram.com/p/DAphE1Lz83r/"))
        let media = try XCTUnwrap(InstagramMediaService.parsePolarisPostResponse(Data(json.utf8), sourceURL: sourceURL))

        XCTAssertEqual(media.media.map(\.kind), [.photo, .video])
        XCTAssertEqual(media.media.first?.url.absoluteString, "https://scontent.cdninstagram.com/slide_one.jpg")
        XCTAssertEqual(media.media.last?.url.absoluteString, "https://scontent.cdninstagram.com/slide_two.mp4")
    }

    func testPolarisPostQueryParserRejectsEmptyPayload() throws {
        let json = #"{"data": null, "status": "ok"}"#
        let sourceURL = try XCTUnwrap(URL(string: "https://www.instagram.com/reel/DcHgDGvsBB9/"))

        XCTAssertNil(InstagramMediaService.parsePolarisPostResponse(Data(json.utf8), sourceURL: sourceURL))
    }

    func testMetadataProviderParserUsesInstagramCDNAuthorAndDate() throws {
        let json = #"""
        {
          "status": "success",
          "data": {
            "title": "Adam Fuhrer (@adamfuhrer) • Instagram reel",
            "author": "Adam Fuhrer",
            "date": "2026-08-16T00:00:00.000Z",
            "description": "127K likes, 500 comments - adamfuhrer on August 16, 2026: “proximity spheres”.",
            "publisher": "Instagram",
            "image": {
              "url": "https://scontent.cdninstagram.com/poster.jpg",
              "type": "jpg",
              "width": 1080,
              "height": 1920
            },
            "video": null
          }
        }
        """#

        let sourceURL = try XCTUnwrap(URL(string: "https://www.instagram.com/reel/DcHgDGvsBB9/"))
        let media = try XCTUnwrap(InstagramMediaService.parseMetadataProviderResponse(Data(json.utf8), sourceURL: sourceURL))

        XCTAssertEqual(media.postID, "DcHgDGvsBB9")
        XCTAssertEqual(media.author, "adamfuhrer")
        XCTAssertEqual(media.media.map(\.kind), [.photo])
        XCTAssertEqual(media.media.first?.url.absoluteString, "https://scontent.cdninstagram.com/poster.jpg")
        XCTAssertEqual(media.postedAt, Date(timeIntervalSince1970: 1_786_838_400))
    }

    func testMetadataProviderParserIgnoresNonInstagramHostImages() throws {
        let json = #"""
        {
          "status": "success",
          "data": {
            "title": "Instagram",
            "description": "",
            "image": {"url": "https://static.cdninstagram.com/rsrc.php/login-wall.png"},
            "video": null
          }
        }
        """#

        let sourceURL = try XCTUnwrap(URL(string: "https://www.instagram.com/reel/DcHgDGvsBB9/"))

        XCTAssertNil(InstagramMediaService.parseMetadataProviderResponse(Data(json.utf8), sourceURL: sourceURL))
    }

    func testBundleDataValidationRejectsPayloadsThatCouldNeverOpen() throws {
        let document = SocialPostArchiveDocument(
            version: 1,
            platform: "Instagram",
            sourceURL: "https://www.instagram.com/reel/DcHgDGvsBB9/",
            postID: "DcHgDGvsBB9",
            author: .init(displayName: "adamfuhrer", handle: "adamfuhrer", profileURL: nil, avatarPath: nil),
            text: "proximity spheres",
            postedAt: nil,
            media: []
        )
        let bundle = try SocialPostArchiveService.createArchiveDataForTesting(document: document, mediaFiles: [])

        XCTAssertTrue(SocialPostArchiveService.isCompleteBundleData(bundle))
        XCTAssertFalse(SocialPostArchiveService.isCompleteBundleData(bundle.dropLast(128)))
        XCTAssertFalse(SocialPostArchiveService.isCompleteBundleData(Data(repeating: 0, count: bundle.count)))
        XCTAssertFalse(SocialPostArchiveService.isCompleteBundleData(Data(bundle.map { $0 ^ 0xFF })))
        XCTAssertFalse(SocialPostArchiveService.isCompleteBundleData(Data()))
    }

    @MainActor
    func testOnDemandInstagramArchiveReopensAfterVaultRoundTrip() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("SocialPostArchiveVaultTests", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        var manifest = try VaultStore.createVault(in: root, passphrase: "123456")
        let key = try VaultStore.unlockVault(in: root, passphrase: "123456").1

        let sourceURL = try XCTUnwrap(URL(string: "https://www.instagram.com/reel/DcHgDGvsBB9/"))
        manifest = try VaultStore.importPayloads([
            ImportPayload(
                data: Data(sourceURL.absoluteString.utf8),
                originalName: "instagram-link.link",
                contentType: .url,
                kind: .link,
                sourceURL: sourceURL.absoluteString
            )
        ], folderURL: root, key: key, currentManifest: manifest)
        let linkEntry = try XCTUnwrap(manifest.entries.first)
        XCTAssertTrue(linkEntry.kind == .link)

        let mediaRoot = root.appendingPathComponent("fixtures", isDirectory: true)
        try FileManager.default.createDirectory(at: mediaRoot, withIntermediateDirectories: true)
        let photoData = Data(repeating: 0x41, count: 640 * 1_024)
        let videoData = Data(repeating: 0x42, count: 4 * 1_024 * 1_024 + 1_024)
        let photoURL = mediaRoot.appendingPathComponent("01.jpg")
        let videoURL = mediaRoot.appendingPathComponent("02.mp4")
        try photoData.write(to: photoURL)
        try videoData.write(to: videoURL)

        let document = SocialPostArchiveDocument(
            version: 1,
            platform: "Instagram",
            sourceURL: sourceURL.absoluteString,
            postID: "DcHgDGvsBB9",
            author: .init(displayName: "Adam Fuhrer", handle: "adamfuhrer", profileURL: "https://www.instagram.com/adamfuhrer/", avatarPath: nil),
            text: "proximity spheres",
            postedAt: Date(timeIntervalSince1970: 1_786_918_176),
            media: [
                .init(
                    id: 0,
                    kind: .photo,
                    path: "media/01.jpg",
                    sourceURL: "https://scontent.cdninstagram.com/poster.jpg",
                    contentTypeIdentifier: "public.jpeg",
                    byteCount: Int64(photoData.count),
                    width: 1080,
                    height: 1350
                ),
                .init(
                    id: 1,
                    kind: .video,
                    path: "media/02.mp4",
                    sourceURL: "https://scontent.cdninstagram.com/reel.mp4",
                    contentTypeIdentifier: "public.mpeg-4",
                    byteCount: Int64(videoData.count),
                    width: 1080,
                    height: 1920
                )
            ]
        )
        let archiveData = try SocialPostArchiveService.createArchiveDataForTesting(
            document: document,
            mediaFiles: [photoURL, videoURL]
        )
        let payload = ImportPayload(
            data: archiveData,
            originalName: "adamfuhrer-DcHgDGvsBB9.\(SocialPostArchiveService.fileExtension)",
            contentType: .contextSocialPost,
            kind: .document,
            sourceURL: sourceURL.absoluteString,
            displayTitle: document.author.displayName
        )
        manifest = try VaultStore.replaceEntryWithPayload(
            linkEntry,
            with: payload,
            folderURL: root,
            key: key,
            currentManifest: manifest
        )
        let archivedEntry = try XCTUnwrap(manifest.entries.first)
        XCTAssertTrue(archivedEntry.isSocialPostArchive)
        XCTAssertEqual(archivedEntry.plainByteCount, Int64(archiveData.count))

        let previewURL = try VaultStore.decryptedPreviewURL(for: archivedEntry, folderURL: root, key: key)
        let decrypted = try Data(contentsOf: previewURL)
        XCTAssertEqual(decrypted, archiveData)

        let loaded = try SocialPostArchiveService.loadArchive(at: previewURL)
        defer { loaded.removeExtractedFiles() }
        XCTAssertEqual(loaded.document.postID, "DcHgDGvsBB9")
        XCTAssertEqual(loaded.media.count, 2)
        XCTAssertEqual(loaded.media.map(\.metadata.kind), [.photo, .video])
        let video = try XCTUnwrap(loaded.media.last)
        let extracted = try await video.preparedFileURL()
        XCTAssertEqual(try Data(contentsOf: extracted), videoData)
    }

    @MainActor
    func testDuplicateRetryLeavesRunningArchiveOperationUntouched() async throws {
        let sourceURL = try XCTUnwrap(URL(string: "https://x.com/example/status/1234567890"))
        let fixture = try makeRetryFixture(sourceURL: sourceURL)
        defer { try? FileManager.default.removeItem(at: fixture.root) }

        await VaultNetworkFetchGate.shared.acquire(for: sourceURL)
        var holdsFetchGate = true
        defer {
            if holdsFetchGate {
                Task { await VaultNetworkFetchGate.shared.release(for: sourceURL) }
            }
        }
        let firstRetry = Task {
            await fixture.model.retrySocialPostArchive(fixture.entry)
        }
        defer { firstRetry.cancel() }

        let runningOperationID: UUID
        for _ in 0..<100 where fixture.model.entryTransferState.operations.isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        runningOperationID = try XCTUnwrap(fixture.model.entryTransferState.operations.first?.id)
        XCTAssertEqual(fixture.model.entryTransferState.operations.count, 1)
        XCTAssertEqual(fixture.model.entryTransferState.activeOperationCount, 1)

        let duplicateRetry = Task {
            await fixture.model.retrySocialPostArchive(fixture.entry)
        }
        await duplicateRetry.value

        XCTAssertEqual(fixture.model.entryTransferState.operations.map(\.id), [runningOperationID])
        XCTAssertEqual(fixture.model.entryTransferState.activeOperationCount, 1)

        firstRetry.cancel()
        holdsFetchGate = false
        await VaultNetworkFetchGate.shared.release(for: sourceURL)
        await firstRetry.value

        XCTAssertEqual(fixture.model.entryTransferState.operations.map(\.id), [runningOperationID])
        XCTAssertEqual(fixture.model.entryTransferState.operations.count, 1)
        XCTAssertFalse(fixture.model.entryTransferState.operations.first?.isActive ?? true)
        XCTAssertTrue(fixture.model.entryTransferState.operations.first?.isError ?? false)
    }

    @MainActor
    func testRetryLockIsReleasedAfterInvalidSourceFailure() async throws {
        let sourceURL = try XCTUnwrap(URL(string: "https://example.com/not-a-social-post"))
        let fixture = try makeRetryFixture(sourceURL: sourceURL)
        defer { try? FileManager.default.removeItem(at: fixture.root) }

        await fixture.model.retrySocialPostArchive(fixture.entry)
        await fixture.model.retrySocialPostArchive(fixture.entry)

        XCTAssertEqual(fixture.model.entryTransferState.operations.count, 2)
        XCTAssertEqual(
            fixture.model.entryTransferState.operations.filter(\.isError).count,
            2
        )
    }

    @MainActor
    func testRetryReturnsItsOwnUnsupportedSourceFailureWithoutNetwork() async throws {
        let sourceURL = try XCTUnwrap(URL(string: "https://example.com/not-a-social-post"))
        let fixture = try makeRetryFixture(sourceURL: sourceURL)
        defer { try? FileManager.default.removeItem(at: fixture.root) }

        let outcome = await fixture.model.retrySocialPostArchiveReportingOutcome(fixture.entry)

        XCTAssertEqual(outcome, .failed("This item doesn’t point at a post Context can archive."))
        XCTAssertEqual(fixture.model.entryTransferState.operations.count, 1)
        XCTAssertTrue(fixture.model.entryTransferState.operations[0].isError)
    }

    @MainActor
    private func makeRetryFixture(sourceURL: URL) throws -> (root: URL, model: VaultViewModel, entry: VaultEntry) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("SocialPostArchiveRetryTests", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        var manifest = try VaultStore.createVault(in: root, passphrase: "123456")
        let key = try VaultStore.unlockVault(in: root, passphrase: "123456").1
        manifest = try VaultStore.importPayloads([
            ImportPayload(
                data: Data(sourceURL.absoluteString.utf8),
                originalName: sourceURL.host ?? sourceURL.absoluteString,
                contentType: .url,
                kind: .link,
                sourceURL: sourceURL.absoluteString
            )
        ], folderURL: root, key: key, currentManifest: manifest)
        let entry = try XCTUnwrap(manifest.entries.first)
        let model = VaultViewModel(testFolderURL: root, key: key, manifest: manifest)
        return (root, model, entry)
    }

    func testContextPostArchiveRoundTripsTextAuthorAndEveryMediaFile() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("SocialPostArchiveTests", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let firstData = Data("first-image".utf8)
        let secondData = Data("second-image".utf8)
        let firstURL = root.appendingPathComponent("first.jpg")
        let secondURL = root.appendingPathComponent("second.jpg")
        try firstData.write(to: firstURL)
        try secondData.write(to: secondURL)

        let document = SocialPostArchiveDocument(
            version: 1,
            platform: "X",
            sourceURL: "https://x.com/3Dcgrooms/status/2084230730755002839",
            postID: "2084230730755002839",
            author: .init(
                displayName: "CGルームズ",
                handle: "3Dcgrooms",
                profileURL: "https://x.com/3Dcgrooms",
                avatarPath: "author/avatar.jpg"
            ),
            text: "A complete archived post",
            postedAt: Date(timeIntervalSince1970: 1_785_754_304),
            media: [
                .init(
                    id: 0,
                    kind: .photo,
                    path: "media/01.jpg",
                    sourceURL: "https://pbs.twimg.com/media/first.jpg?name=orig",
                    contentTypeIdentifier: "public.jpeg",
                    byteCount: Int64(firstData.count),
                    width: 1600,
                    height: 2000
                ),
                .init(
                    id: 1,
                    kind: .photo,
                    path: "media/02.jpg",
                    sourceURL: "https://pbs.twimg.com/media/second.jpg?name=orig",
                    contentTypeIdentifier: "public.jpeg",
                    byteCount: Int64(secondData.count),
                    width: 1600,
                    height: 2000
                )
            ]
        )
        let avatar = Data("avatar".utf8)
        let archiveData = try SocialPostArchiveService.createArchiveDataForTesting(
            document: document,
            mediaFiles: [firstURL, secondURL],
            avatarData: avatar
        )
        let archiveURL = root.appendingPathComponent("post.contextpost")
        try archiveData.write(to: archiveURL)

        let loaded = try SocialPostArchiveService.loadArchive(at: archiveURL)
        defer { loaded.removeExtractedFiles() }

        XCTAssertEqual(loaded.document, document)
        XCTAssertEqual(loaded.media.count, 2)
        XCTAssertEqual(try Data(contentsOf: loaded.media[0].fileURL), firstData)
        XCTAssertEqual(try Data(contentsOf: loaded.media[1].fileURL), secondData)
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(loaded.avatarURL)), avatar)

        let lazy = try SocialPostArchiveService.loadArchive(at: archiveURL, extractMedia: false)
        XCTAssertEqual(lazy.document, document)
        XCTAssertFalse(FileManager.default.fileExists(atPath: lazy.media[0].fileURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: lazy.media[1].fileURL.path))
        async let firstRequest = lazy.media[0].preparedFileURL()
        async let duplicateRequest = lazy.media[0].preparedFileURL()
        let (first, duplicate) = try await (firstRequest, duplicateRequest)
        XCTAssertEqual(first, duplicate)
        XCTAssertEqual(try Data(contentsOf: first), firstData)
        XCTAssertFalse(FileManager.default.fileExists(atPath: lazy.media[1].fileURL.path))
        let second = try await lazy.media[1].preparedFileURL()
        XCTAssertEqual(try Data(contentsOf: second), secondData)
        await lazy.extraction?.close()
        XCTAssertFalse(FileManager.default.fileExists(atPath: lazy.extractionRoot.path))
        do {
            _ = try await lazy.media[0].preparedFileURL()
            XCTFail("A closed archive must not recreate extracted files.")
        } catch is CancellationError {
        }
    }

    func testContextPostArchiveRejectsMisreportedMediaBytesBeforeCreation() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("SocialPostArchiveValidationTests", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let mediaData = Data("complete-image".utf8)
        let mediaURL = root.appendingPathComponent("image.jpg")
        try mediaData.write(to: mediaURL)
        let document = SocialPostArchiveDocument(
            version: 1,
            platform: "Reddit",
            sourceURL: "https://www.reddit.com/r/example/comments/complete/post/",
            postID: "complete",
            author: .init(
                displayName: "archive_user",
                handle: "archive_user",
                profileURL: nil,
                avatarPath: nil
            ),
            text: "Every declared byte must be present.",
            postedAt: nil,
            media: [
                .init(
                    id: 0,
                    kind: .photo,
                    path: "media/01.jpg",
                    sourceURL: "https://i.redd.it/complete.jpg",
                    contentTypeIdentifier: "public.jpeg",
                    byteCount: Int64(mediaData.count + 1),
                    width: 1200,
                    height: 900
                )
            ]
        )

        XCTAssertThrowsError(try SocialPostArchiveService.createArchiveDataForTesting(
            document: document,
            mediaFiles: [mediaURL]
        ))
    }

    func testContextPostArchiveRejectsCollidingMediaPaths() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("SocialPostArchivePathTests", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let first = Data("first".utf8)
        let second = Data("second".utf8)
        let firstURL = root.appendingPathComponent("first.jpg")
        let secondURL = root.appendingPathComponent("second.jpg")
        try first.write(to: firstURL)
        try second.write(to: secondURL)
        let document = SocialPostArchiveDocument(
            version: 1,
            platform: "Tumblr",
            sourceURL: "https://example.tumblr.com/post/123/example",
            postID: "123",
            author: .init(displayName: "example", handle: "example", profileURL: nil, avatarPath: nil),
            text: "Two media items cannot overwrite the same archive path.",
            postedAt: nil,
            media: [
                .init(
                    id: 0, kind: .photo, path: "media/item.jpg",
                    sourceURL: "https://64.media.tumblr.com/first.jpg",
                    contentTypeIdentifier: "public.jpeg", byteCount: Int64(first.count), width: nil, height: nil
                ),
                .init(
                    id: 1, kind: .photo, path: "media/item.jpg",
                    sourceURL: "https://64.media.tumblr.com/second.jpg",
                    contentTypeIdentifier: "public.jpeg", byteCount: Int64(second.count), width: nil, height: nil
                )
            ]
        )

        XCTAssertThrowsError(try SocialPostArchiveService.createArchiveDataForTesting(
            document: document,
            mediaFiles: [firstURL, secondURL]
        ))
    }

    func testInstagramParserPreservesMixedCarouselOrderAndPostMetadata() throws {
        let json = #"""
        {
          "data": {
            "xdt_shortcode_media": {
              "taken_at_timestamp": 1785754304,
              "owner": {
                "username": "roommaker",
                "profile_pic_url": "https://cdninstagram.com/avatar.jpg"
              },
              "edge_media_to_caption": {
                "edges": [{"node": {"text": "A complete carousel caption"}}]
              },
              "edge_sidecar_to_children": {
                "edges": [
                  {"node": {
                    "is_video": false,
                    "display_url": "https://cdninstagram.com/first.jpg",
                    "dimensions": {"width": 1080, "height": 1350}
                  }},
                  {"node": {
                    "is_video": true,
                    "video_url": "https://cdninstagram.com/second.mp4",
                    "display_url": "https://cdninstagram.com/second-cover.jpg",
                    "dimensions": {"width": 1080, "height": 1920}
                  }}
                ]
              }
            }
          }
        }
        """#
        let sourceURL = try XCTUnwrap(URL(string: "https://www.instagram.com/p/Carousel123/?igsh=test"))

        let post = try XCTUnwrap(InstagramMediaService.parseGraphQLResponse(Data(json.utf8), sourceURL: sourceURL))

        XCTAssertEqual(post.postID, "Carousel123")
        XCTAssertEqual(post.author, "roommaker")
        XCTAssertEqual(post.caption, "A complete carousel caption")
        XCTAssertEqual(post.media.map(\.kind), [.photo, .video])
        XCTAssertEqual(post.media.map(\.url.absoluteString), [
            "https://cdninstagram.com/first.jpg",
            "https://cdninstagram.com/second.mp4"
        ])
        XCTAssertEqual(post.media[1].thumbnailURL?.absoluteString, "https://cdninstagram.com/second-cover.jpg")
    }

    func testInstagramHTMLParserHandlesStoryMetadataAndMixedMedia() throws {
        let html = #"""
        <html>
          <head>
            <meta property="og:title" content="storyuser on Instagram">
            <meta property="og:description" content="Story caption">
          </head>
          <script>
            {"display_url":"https:\/\/scontent.cdninstagram.com\/story-first.jpg",
             "video_url":"https:\/\/scontent.cdninstagram.com\/story-second.mp4"}
          </script>
        </html>
        """#
        let sourceURL = try XCTUnwrap(URL(string: "https://www.instagram.com/stories/storyuser/123456789/"))

        let post = try XCTUnwrap(InstagramMediaService.parseHTML(html, sourceURL: sourceURL))

        XCTAssertEqual(post.postID, "123456789")
        XCTAssertEqual(post.author, "storyuser")
        XCTAssertEqual(post.caption, "Story caption")
        XCTAssertEqual(post.media.map(\.kind), [.photo, .video])
        XCTAssertEqual(post.media.map(\.url.absoluteString), [
            "https://scontent.cdninstagram.com/story-first.jpg",
            "https://scontent.cdninstagram.com/story-second.mp4"
        ])
    }

    func testInstagramLoginWalledReelUsesOEmbedPoster() throws {
        let html = #"""
        <html>
          <head>
            <meta property="og:title" content="Adam Fuhrer on Instagram: &quot;proximity spheres&quot;">
            <meta property="og:description" content="105K likes, 411 comments - adamfuhrer on August 16, 2026: &quot;proximity spheres&quot;. ">
            <meta property="og:image" content="https://scontent-lga3-2.cdninstagram.com/v/t51.82787-15/778852690_poster.jpg">
            <link rel="apple-touch-icon" sizes="180x180" href="https://static.cdninstagram.com/rsrc.php/yw/r/app-icon.webp">
          </head>
        </html>
        """#
        let sourceURL = try XCTUnwrap(URL(string: "https://www.instagram.com/reel/DcHgDGvsBB9/?stkn=amQ1OTVkbHV2b2Y="))

        let post = try XCTUnwrap(InstagramMediaService.parseHTML(html, sourceURL: sourceURL))

        XCTAssertEqual(post.postID, "DcHgDGvsBB9")
        XCTAssertEqual(post.media.count, 1)
        XCTAssertEqual(
            post.media.first?.url.absoluteString,
            "https://scontent-lga3-2.cdninstagram.com/v/t51.82787-15/778852690_poster.jpg"
        )
        // A poster is enough for an initial import, which keeps the entry
        // viewable when Instagram withholds the video.
        XCTAssertTrue(InstagramMediaService.satisfiesMediaRequirement(post, for: sourceURL))
        // Retry Archive asks for video explicitly and must refuse the still.
        XCTAssertFalse(InstagramMediaService.satisfiesMediaRequirement(post, for: sourceURL, requiresVideo: true))
        XCTAssertTrue(InstagramMediaService.isVideoPostURL(sourceURL))
        let sharedReel = try XCTUnwrap(URL(string: "https://www.instagram.com/share/reel/BAiXMQnHdg/"))
        XCTAssertTrue(InstagramMediaService.isVideoPostURL(sharedReel))
        XCTAssertFalse(InstagramMediaService.satisfiesMediaRequirement(post, for: sharedReel, requiresVideo: true))
        XCTAssertFalse(post.caption.localizedCaseInsensitiveContains("instagram"))
        XCTAssertTrue(post.caption.contains("proximity spheres"))
    }

    func testInstagramOEmbedProvidesPosterAuthorAndTitle() throws {
        let json = #"""
        {
          "author_name": "adamfuhrer",
          "title": "proximity spheres",
          "thumbnail_url": "https://scontent-lga3-2.cdninstagram.com/v/t51.82787-15/778852690_poster.jpg",
          "thumbnail_width": 640,
          "thumbnail_height": 1137
        }
        """#
        let sourceURL = try XCTUnwrap(URL(string: "https://www.instagram.com/reel/DcHgDGvsBB9/?stkn=amQ1OTVkbHV2b2Y="))

        let post = try XCTUnwrap(InstagramMediaService.parseOEmbedResponse(Data(json.utf8), sourceURL: sourceURL))

        XCTAssertEqual(post.postID, "DcHgDGvsBB9")
        XCTAssertEqual(post.author, "adamfuhrer")
        XCTAssertEqual(post.caption, "proximity spheres")
        XCTAssertEqual(post.media.map(\.kind), [.photo])
        XCTAssertEqual(
            post.media.first?.url.absoluteString,
            "https://scontent-lga3-2.cdninstagram.com/v/t51.82787-15/778852690_poster.jpg"
        )
        XCTAssertEqual(post.media.first?.width, 640)
        XCTAssertEqual(post.media.first?.height, 1137)
    }

    func testInstagramEmbedContextRejectsPosterOnlyReel() throws {
        let html = #"""
        <html><body><script>"init",[],[{"contextJSON":"{\"context\":{\"type\":\"GraphVideo\",\"shortcode\":\"DcHgDGvsBB9\"},\"gql_data\":{\"shortcode_media\":{\"__typename\":\"GraphVideo\",\"shortcode\":\"DcHgDGvsBB9\",\"is_video\":true,\"display_url\":\"https://scontent.cdninstagram.com/poster.jpg\",\"display_resources\":[{\"src\":\"https://scontent.cdninstagram.com/poster-small.jpg\",\"config_width\":320},{\"src\":\"https://scontent.cdninstagram.com/poster.jpg\",\"config_width\":720}],\"dimensions\":{\"width\":720,\"height\":1280},\"owner\":{\"username\":\"adamfuhrer\",\"profile_pic_url\":\"https://scontent.cdninstagram.com/avatar.jpg\"},\"edge_media_to_caption\":{\"edges\":[{\"node\":{\"text\":\"proximity spheres\"}}]}}}}"}]</script></body></html>
        """#
        let sourceURL = try XCTUnwrap(URL(string: "https://www.instagram.com/reel/DcHgDGvsBB9/?stkn=amQ1OTVkbHV2b2Y="))

        XCTAssertNil(InstagramMediaService.parseEmbedContext(html, sourceURL: sourceURL))
    }

    func testInstagramCurrentGraphQLParsesReelVideoInsteadOfPoster() throws {
        let json = #"""
        {
          "data": {
            "xig_polaris_media": {
              "if_not_gated_logged_out": {
                "media_type": 2,
                "taken_at": 1785754304,
                "user": {"username": "roommaker", "profile_pic_url": "https://cdninstagram.com/avatar.jpg"},
                "caption": {"text": "Actual reel"},
                "image_versions2": {"candidates": [{"url": "https://cdninstagram.com/poster.jpg", "width": 720, "height": 1280}]},
                "video_versions": [{"url": "https://cdninstagram.com/reel.mp4", "width": 720, "height": 1280}]
              }
            }
          }
        }
        """#
        let sourceURL = try XCTUnwrap(URL(string: "https://www.instagram.com/reel/DcHgDGvsBB9/"))

        let post = try XCTUnwrap(InstagramMediaService.parseGraphQLResponse(Data(json.utf8), sourceURL: sourceURL))

        XCTAssertEqual(post.author, "roommaker")
        XCTAssertEqual(post.caption, "Actual reel")
        XCTAssertEqual(post.media.map(\.kind), [.video])
        XCTAssertEqual(post.media.first?.url.absoluteString, "https://cdninstagram.com/reel.mp4")
        XCTAssertEqual(post.media.first?.thumbnailURL?.absoluteString, "https://cdninstagram.com/poster.jpg")
    }

    func testInstagramEmbedContextPreservesEveryCarouselItem() throws {
        let html = #"""
        <script>"init",[],[{"contextJSON":"{\"gql_data\":{\"shortcode_media\":{\"shortcode\":\"Carousel123\",\"owner\":{\"username\":\"roommaker\"},\"edge_sidecar_to_children\":{\"edges\":[{\"node\":{\"is_video\":false,\"display_url\":\"https://cdninstagram.com/first.jpg\"}},{\"node\":{\"is_video\":true,\"video_url\":\"https://cdninstagram.com/second.mp4\",\"display_url\":\"https://cdninstagram.com/second-cover.jpg\"}},{\"node\":{\"is_video\":false,\"display_url\":\"https://cdninstagram.com/third.jpg\"}}]}}}}"}]</script>
        """#
        let sourceURL = try XCTUnwrap(URL(string: "https://www.instagram.com/p/Carousel123/"))

        let post = try XCTUnwrap(InstagramMediaService.parseEmbedContext(html, sourceURL: sourceURL))

        XCTAssertEqual(post.media.map(\.kind), [.photo, .video, .photo])
        XCTAssertEqual(post.media.map(\.url.absoluteString), [
            "https://cdninstagram.com/first.jpg",
            "https://cdninstagram.com/second.mp4",
            "https://cdninstagram.com/third.jpg"
        ])
    }

    func testTumblrHTMLParserPreservesTextAndOrderedMixedMedia() throws {
        let html = #"""
        <html>
          <head>
            <title>Ignored fallback title</title>
            <meta property="og:title" content="A Tumblr post title">
            <meta name="tumblr:blog_name" content="photoblog">
            <meta property="og:description" content="A full post description &amp; note.">
            <meta property="article:published_time" content="2026-08-11T16:00:00Z">
          </head>
          <article>
            <p>First paragraph of the post.</p>
            <img src="https://64.media.tumblr.com/first.jpg">
            <video><source src="https://va.media.tumblr.com/tumblr_video.mp4"></video>
            <p>Second paragraph.</p>
          </article>
        </html>
        """#
        let sourceURL = try XCTUnwrap(URL(string: "https://photoblog.tumblr.com/post/987654321/post-title"))

        let post = try XCTUnwrap(TumblrMediaService.parseHTML(html, fallbackURL: sourceURL))

        XCTAssertEqual(post.postID, "987654321")
        XCTAssertEqual(post.author, "photoblog")
        XCTAssertTrue(post.text.contains("A Tumblr post title"))
        XCTAssertTrue(post.text.contains("A full post description & note."))
        XCTAssertTrue(post.text.contains("First paragraph of the post."))
        XCTAssertTrue(post.text.contains("Second paragraph."))
        XCTAssertEqual(post.media.map(\.kind), [.photo, .video])
        XCTAssertEqual(post.media.map(\.url.absoluteString), [
            "https://64.media.tumblr.com/first.jpg",
            "https://va.media.tumblr.com/tumblr_video.mp4"
        ])
        XCTAssertEqual(post.postedAt, ISO8601DateFormatter().date(from: "2026-08-11T16:00:00Z"))
    }

    func testTumblrExtractsOnlyRequestedStructuredPostMedia() throws {
        let html = #"""
        <html><body>
        <img src="https://64.media.tumblr.com/sidebar.jpg">
        <script type="application/json">{"posts":[
          {"id":"111111","content":[{"type":"image","media":[{"url":"https://64.media.tumblr.com/other.jpg","width":1000}]}]},
          {"id":"987654321","content":[
            {"type":"image","media":[{"url":"https://64.media.tumblr.com/small.jpg","width":100},{"url":"https://64.media.tumblr.com/full.jpg","width":1600}]},
            {"type":"video","url":"https://va.media.tumblr.com/movie.mp4","poster":[{"url":"https://64.media.tumblr.com/poster.jpg"}]},
            {"type":"image","media":[{"url":"https://64.media.tumblr.com/second.jpg","width":800}]}
          ]}
        ]}</script>
        <article><img src="https://64.media.tumblr.com/recommendation.jpg"></article>
        </body></html>
        """#
        let url = try XCTUnwrap(URL(string: "https://www.tumblr.com/blog/987654321/title"))
        let post = try XCTUnwrap(TumblrMediaService.parseHTML(html, fallbackURL: url))
        XCTAssertEqual(post.media.map(\.url.absoluteString), [
            "https://64.media.tumblr.com/full.jpg", "https://va.media.tumblr.com/movie.mp4", "https://64.media.tumblr.com/second.jpg"
        ])
    }

    @MainActor
    func testTumblrGalleryPaginationUsesTimestampNotOffset() {
        let items = TumblrAPIConnection.galleryQueryItems(clientID: "test", before: 1_609_459_200)
        XCTAssertEqual(items.first(where: { $0.name == "before" })?.value, "1609459200")
        XCTAssertNil(items.first(where: { $0.name == "offset" }))
        XCTAssertEqual(items.first(where: { $0.name == "reblog_info" })?.value, "true")
    }

    func testTumblrGalleryKeepsOriginalAttributionAndReblogText() throws {
        let data = Data(#"""
        {"response":{"posts":[{"id_string":"123456","blog_name":"collector","timestamp":1000,"note_count":42,"tags":["art"],"trail":[{"blog":{"name":"artist"},"post":{"id":"111111"},"content":[{"type":"text","text":"Original caption"},{"type":"image","media":[{"url":"https://64.media.tumblr.com/art.jpg","width":1000}]}]}],"content":[{"type":"text","text":"Reblog comment"}]},{"id_string":"222222","blog_name":"collector","trail":[],"content":[{"type":"image","media":[{"url":"https://64.media.tumblr.com/own.jpg","width":1000}]}]}]}}
        """#.utf8)
        let posts = try XCTUnwrap(TumblrMediaService.parseGalleryPage(data, blog: "collector")).posts
        XCTAssertEqual(posts.count, 2)
        XCTAssertEqual(posts[0].originalAuthor, "artist")
        XCTAssertEqual(posts[0].originalPostURL?.absoluteString, "https://www.tumblr.com/artist/111111")
        XCTAssertEqual(posts[0].sections.map(\.text), ["Original caption", "Reblog comment"])
        XCTAssertEqual(posts[0].sections.map(\.author), ["artist", "collector"])
        XCTAssertEqual(posts[0].isReblog, true)
        XCTAssertEqual(posts[1].isReblog, false)
        XCTAssertEqual(posts[0].tags, ["art"])
        XCTAssertEqual(posts[0].noteCount, 42)
    }

    func testTumblrGalleryPageCountsTextPostsAndPreservesMediaOrder() throws {
        let data = Data(#"""
        {"response":{"posts":[{"id_string":"100001","timestamp":1000,"content":[{"type":"text","text":"Caption"},{"type":"image","media":[{"url":"https://64.media.tumblr.com/small.jpg","width":100},{"url":"https://64.media.tumblr.com/full.jpg","width":1200}]},{"type":"video","url":"https://va.media.tumblr.com/clip.mp4"}]},{"id_string":"100002","content":[{"type":"text","text":"No media"}]}]}}
        """#.utf8)
        let page = try XCTUnwrap(TumblrMediaService.parseGalleryPage(data, blog: "photoblog"))
        XCTAssertEqual(page.count, 2)
        XCTAssertEqual(page.posts.count, 1)
        XCTAssertEqual(page.posts[0].media.map(\.url.absoluteString), ["https://64.media.tumblr.com/full.jpg", "https://va.media.tumblr.com/clip.mp4"])
        XCTAssertEqual(page.posts[0].sections.first?.text, "Caption")
        XCTAssertEqual(page.posts[0].postedAt, Date(timeIntervalSince1970: 1000))
    }

    func testTumblrAPIResponseSelectsRequestedPost() throws {
        let data = Data(#"""
        {"response":{"posts":[{"id_string":"123456","content":[{"type":"image","media":[{"url":"https://64.media.tumblr.com/other.jpg","width":1000}]}]},{"id_string":"987654321","blog_name":"photoblog","content":[{"type":"text","text":"A caption"},{"type":"image","media":[{"url":"https://64.media.tumblr.com/small.jpg","width":100},{"url":"https://64.media.tumblr.com/full.jpg","width":1200}]}]}]}}
        """#.utf8)
        let url = try XCTUnwrap(URL(string: "https://www.tumblr.com/photoblog/987654321/title"))
        let post = try XCTUnwrap(TumblrMediaService.parseAPIResponse(data, sourceURL: url))
        XCTAssertEqual(post.author, "photoblog")
        XCTAssertEqual(post.sections.first?.text, "A caption")
        XCTAssertEqual(post.imageURLs.map(\.absoluteString), ["https://64.media.tumblr.com/full.jpg"])
        XCTAssertEqual(TumblrMediaService.apiPostAddress(url)?.blog, "photoblog")
        let viewURL = try XCTUnwrap(URL(string: "https://www.tumblr.com/blog/view/photoblog/987654321"))
        XCTAssertEqual(TumblrMediaService.apiPostAddress(viewURL)?.blog, "photoblog")
    }

    func testTumblrScopesHTMLToTargetArticleAndUsesLargestSrcset() throws {
        let html = #"""
        <img src="https://64.media.tumblr.com/avatar.jpg">
        <article data-post-id="123456"><img src="https://64.media.tumblr.com/other.jpg"></article>
        <article data-post-id="987654321">
        <video src="https://va.media.tumblr.com/movie.mp4"></video>
        <img src="https://64.media.tumblr.com/thumb.jpg" srcset="https://64.media.tumblr.com/small.jpg 100w, https://64.media.tumblr.com/full.jpg 1200w">
        </article>
        """#
        let url = try XCTUnwrap(URL(string: "https://blog.tumblr.com/post/987654321/title"))
        let post = try XCTUnwrap(TumblrMediaService.parseHTML(html, fallbackURL: url))
        XCTAssertEqual(post.media.map(\.url.absoluteString), ["https://va.media.tumblr.com/movie.mp4", "https://64.media.tumblr.com/full.jpg"])
    }

    func testRedditJSONParserPreservesAuthorTextAndGalleryOrder() throws {
        let json = #"""
        [
          {
            "data": {
              "children": [
                {
                  "data": {
                    "id": "abc123",
                    "author": "archive_user",
                    "title": "Gallery title",
                    "selftext": "Full post body",
                    "created_utc": 1785754304,
                    "gallery_data": {
                      "items": [
                        {"media_id": "second"},
                        {"media_id": "first"}
                      ]
                    },
                    "media_metadata": {
                      "first": {
                        "e": "Image",
                        "s": {"u": "https://i.redd.it/first.jpg", "x": 1200, "y": 900}
                      },
                      "second": {
                        "e": "Image",
                        "s": {"u": "https://i.redd.it/second.jpg", "x": 900, "y": 1200}
                      }
                    }
                  }
                }
              ]
            }
          }
        ]
        """#
        let root = try JSONSerialization.jsonObject(with: Data(json.utf8))
        let sourceURL = try XCTUnwrap(URL(string: "https://www.reddit.com/r/pics/comments/abc123/gallery_title/"))

        let post = try XCTUnwrap(RedditMediaService.parseJSONResponse(root, fallbackURL: sourceURL))

        XCTAssertEqual(post.postID, "abc123")
        XCTAssertEqual(post.author, "archive_user")
        XCTAssertEqual(post.text, "Gallery title\n\nFull post body")
        XCTAssertEqual(post.media.map(\.url.absoluteString), [
            "https://i.redd.it/second.jpg",
            "https://i.redd.it/first.jpg"
        ])
        XCTAssertEqual(post.media.map(\.kind), [.photo, .photo])
    }

    func testRedditEmbedParserPreservesCanonicalIdentityTextAndGalleryOrder() throws {
        let html = #"""
        <div id="canonical-url-updater" value="https://www.reddit.com/r/pokemon/comments/1vllild/psyduck_free_of_their_headache/"></div>
        <div id="t3_1vllild-embed-wrapper">
          <a href="https://www.reddit.com/user/VolatileMushroom/?utm_source=embedv2">VolatileMushroom</a>
          <faceplate-timeago ts="2026-08-11T15:59:23.747Z"></faceplate-timeago>
          <h1>Psyduck free of their headache</h1>
          <div class="snippet"><p>Painting i did of my favorite pokemon</p></div>
          <li slot="page-1"><img srcset="https://preview.redd.it/first.jpg?width=320&amp;s=a 320w, https://preview.redd.it/first.jpg?width=1080&amp;s=b 1080w"></li>
          <li slot="page-2"><img src="https://preview.redd.it/second.jpg?width=640&amp;s=c"></li>
        </div>
        """#
        let shortURL = try XCTUnwrap(URL(string: "https://www.reddit.com/r/pokemon/s/7Gvm2m63a5"))
        let post = try XCTUnwrap(RedditMediaService.parseEmbedHTML(html, fallbackURL: shortURL))

        XCTAssertEqual(post.postID, "1vllild")
        XCTAssertEqual(post.author, "VolatileMushroom")
        XCTAssertEqual(post.text, "Psyduck free of their headache\n\nPainting i did of my favorite pokemon")
        XCTAssertEqual(post.media.map(\.url.absoluteString), [
            "https://preview.redd.it/first.jpg?width=1080&s=b",
            "https://preview.redd.it/second.jpg?width=640&s=c"
        ])
        XCTAssertNotNil(post.postedAt)
    }

    func testRedditEmbedParserCapturesLinkedRedgifsAndFullVideoPlaylist() throws {
        let html = #"""
        <div id="t3_1wsq3n7-embed-wrapper">
          <faceplate-tracker data="{&quot;post&quot;:{&quot;id&quot;:&quot;t3_1wsq3n7&quot;,&quot;url&quot;:&quot;https://www.redgifs.com/watch/hardwellgroomedaustraliankestrel&quot;,&quot;nsfw&quot;:true}}"></faceplate-tracker>
          <h1>Clip</h1>
          <shreddit-player src="https://v.redd.it/24yyp0zjnbsh1/HLSPlaylist.m3u8?f=hd%2ChlsSpecOrder&amp;v=1" class="block" poster="https://external-preview.redd.it/poster.jpeg?width=640&amp;s=x" preview="https://v.redd.it/24yyp0zjnbsh1/CMAF_96.mp4"></shreddit-player>
        </div>
        """#
        let url = try XCTUnwrap(URL(string: "https://www.reddit.com/r/test/comments/1wsq3n7/clip/"))
        let post = try XCTUnwrap(RedditMediaService.parseEmbedHTML(html, fallbackURL: url))

        XCTAssertEqual(post.linkedURL?.absoluteString, "https://www.redgifs.com/watch/hardwellgroomedaustraliankestrel")
        XCTAssertEqual(post.hlsPlaylistURL?.host, "v.redd.it")
        XCTAssertEqual(post.media.first?.thumbnailURL?.absoluteString, "https://external-preview.redd.it/poster.jpeg?width=640&s=x")

        let playlist = """
        #EXTM3U
        #EXT-X-STREAM-INF:BANDWIDTH=1886117,RESOLUTION=1280x720,FRAME-RATE=30
        CMAF_720.m3u8
        #EXT-X-STREAM-INF:BANDWIDTH=3886117,RESOLUTION=1920x1080,FRAME-RATE=30
        CMAF_1080.m3u8
        #EXT-X-STREAM-INF:BANDWIDTH=149556,RESOLUTION=391x220,FRAME-RATE=30
        CMAF_220.m3u8
        """
        let best = try XCTUnwrap(RedditMediaService.bestHLSVariant(in: playlist))
        XCTAssertEqual(best.name, "CMAF_1080")
        XCTAssertEqual(best.height, 1080)
    }

    func testRedditEmbedParserSavesOriginalGIFInsteadOfMP4Rendition() throws {
        let html = #"""
        <div id="canonical-url-updater" value="https://www.reddit.com/r/gifs/comments/1wf5r60/happiness_can_be_bought/"></div>
        <div id="t3_1wf5r60-embed-wrapper">
          <h1>Happiness can be bought</h1>
          <shreddit-player src="https://preview.redd.it/9csqho9u1aph1.gif?width=480&amp;format=mp4&amp;s=065b" autoplay gif post-id="t3_1wf5r60" poster="https://preview.redd.it/happiness-can-be-bought-v0-9csqho9u1aph1.gif?format=png8&amp;s=9f3a"></shreddit-player>
        </div>
        """#
        let url = try XCTUnwrap(URL(string: "https://www.reddit.com/r/gifs/comments/1wf5r60/happiness_can_be_bought/"))
        let post = try XCTUnwrap(RedditMediaService.parseEmbedHTML(html, fallbackURL: url))

        XCTAssertEqual(post.media.map(\.kind), [.animatedGIF])
        XCTAssertEqual(post.media.first?.url.absoluteString, "https://i.redd.it/9csqho9u1aph1.gif")
    }

    func testAnimatedGIFTranscodesToScrubbableMovie() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let gif = root.appendingPathComponent("clip.gif")
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(gif as CFURL, UTType.gif.identifier as CFString, 4, nil))
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        for color in [UIColor.red, .green, .blue, .yellow] {
            let frame = UIGraphicsImageRenderer(size: CGSize(width: 61, height: 40), format: format).image { context in
                color.setFill()
                context.fill(CGRect(x: 0, y: 0, width: 61, height: 40))
            }
            let properties = [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: 0.25]] as CFDictionary
            CGImageDestinationAddImage(destination, try XCTUnwrap(frame.cgImage), properties)
        }
        XCTAssertTrue(CGImageDestinationFinalize(destination))

        let movie = root.appendingPathComponent("clip.mp4")
        let transcoded = await AnimatedGIFTranscoder.transcode(gif, to: movie)
        XCTAssertTrue(transcoded)
        XCTAssertTrue(AnimatedGIFTranscoder.isMPEG4(at: movie))

        let asset = AVURLAsset(url: movie)
        let duration = try await asset.load(.duration).seconds
        XCTAssertEqual(duration, 1.0, accuracy: 0.05)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        let track = try XCTUnwrap(tracks.first)
        let size = try await track.load(.naturalSize)
        XCTAssertEqual(size, CGSize(width: 60, height: 40))

        // A movie archived under a .gif name opens through a playable alias.
        let misnamed = root.appendingPathComponent("legacy.gif")
        try FileManager.default.copyItem(at: movie, to: misnamed)
        XCTAssertEqual(AnimatedGIFTranscoder.playableURL(for: misnamed).pathExtension, "mp4")
        XCTAssertEqual(AnimatedGIFTranscoder.playableURL(for: gif), gif)
    }

    func testTikTokPhotoPostsFetchTheVideoPathThatCarriesItemData() throws {
        let photo = try XCTUnwrap(URL(string: "https://www.tiktok.com/@mens.guidance/photo/7467226363544554770"))
        XCTAssertEqual(TikTokMediaService.pageURL(for: photo).absoluteString,
                       "https://www.tiktok.com/@mens.guidance/video/7467226363544554770")
    }

    @MainActor
    func testSocialPostArchiveThumbnailExtractionAndBackfill() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("SocialPostArchiveThumbTests", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let image = UIGraphicsImageRenderer(size: CGSize(width: 100, height: 100)).image { context in
            UIColor.systemBlue.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 100, height: 100))
        }
        let photoData = try XCTUnwrap(image.jpegData(compressionQuality: 0.8))
        let photoURL = root.appendingPathComponent("photo.jpg")
        try photoData.write(to: photoURL)

        let document = SocialPostArchiveDocument(
            version: 1,
            platform: "Instagram",
            sourceURL: "https://www.instagram.com/p/test123/",
            postID: "test123",
            author: SocialPostArchiveDocument.Author(displayName: "Test Author", handle: "test", profileURL: nil, avatarPath: nil),
            text: "Post caption",
            postedAt: Date(),
            media: [
                SocialPostArchiveDocument.Media(
                    id: 0,
                    kind: .photo,
                    path: "media/01.jpg",
                    sourceURL: "https://example.com/photo.jpg",
                    contentTypeIdentifier: UTType.jpeg.identifier,
                    byteCount: Int64(photoData.count),
                    width: 100,
                    height: 100
                )
            ]
        )
        let archiveData = try SocialPostArchiveService.createArchiveDataForTesting(document: document, mediaFiles: [photoURL])
        let archiveURL = root.appendingPathComponent("test.contextpost")
        try archiveData.write(to: archiveURL)

        // 1. Verify direct thumbnail extraction from archive file
        let extractedThumb = SocialPostArchiveService.thumbnailData(forArchiveAt: archiveURL)
        XCTAssertNotNil(extractedThumb)
        if let extractedThumb {
            XCTAssertNotNil(UIImage(data: extractedThumb))
        }

        // 2. Verify thumbnail backfill when document post has no thumbnailBlobName
        let emptyManifest = try VaultStore.createVault(in: root.appendingPathComponent("vault"), passphrase: "password")
        let key = try VaultStore.unlockVault(in: root.appendingPathComponent("vault"), passphrase: "password").1
        let payload = ImportPayload(
            data: archiveData,
            originalName: "test.contextpost",
            contentType: .contextSocialPost,
            kind: .document,
            displayTitle: "Test Post",
            thumbnailData: nil
        )
        var manifest = try VaultStore.importPayloads(
            [payload],
            folderURL: root.appendingPathComponent("vault"),
            key: key,
            currentManifest: emptyManifest
        )
        // Ensure thumbnailBlobName is nil to test backfill
        var entry = try XCTUnwrap(manifest.entries.first)
        if let thumbName = entry.thumbnailBlobName {
            VaultThumbnailCache.remove(entryID: entry.id, thumbnailBlobName: thumbName)
            try? FileManager.default.removeItem(at: root.appendingPathComponent("vault/objects").appendingPathComponent(thumbName))
            entry.thumbnailBlobName = nil
            manifest.entries[0] = entry
        }

        let model = VaultViewModel(testFolderURL: root.appendingPathComponent("vault"), key: key, manifest: manifest)
        let thumbURL = await model.thumbnailURL(for: entry)
        let url = try XCTUnwrap(thumbURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        XCTAssertNotNil(UIImage(contentsOfFile: url.path))
        XCTAssertNotNil(model.manifest.entries.first?.thumbnailBlobName)
    }

    // MARK: - Instagram resolver payloads

    func testSocialResolverParsesSinglePhotoPost() throws {
        // Shape returned by aiograpi-rest GET /media: an aiograpi Media model.
        let payload = Data(#"""
        {
          "pk": 3018631686377054838,
          "id": "3018631686377054838_111111",
          "code": "CnkVYZ-PiJ2",
          "taken_at": "2026-09-01T12:34:56+00:00",
          "media_type": 1,
          "image_versions2": {
            "candidates": [
              {"url": "https://scontent.cdninstagram.com/small.jpg", "width": 320, "height": 400},
              {"url": "https://scontent.cdninstagram.com/large.jpg", "width": 1080, "height": 1350}
            ]
          },
          "thumbnail_url": "https://scontent.cdninstagram.com/thumb.jpg",
          "caption_text": "proximity spheres",
          "user": {"pk": "111111", "username": "someone", "profile_pic_url": "https://scontent.cdninstagram.com/avatar.jpg"}
        }
        """#.utf8)
        let media = try XCTUnwrap(SocialResolver.parseMediaResponse(
            payload,
            sourceURL: URL(string: "https://www.instagram.com/p/CnkVYZ-PiJ2/")!
        ))
        XCTAssertEqual(media.postID, "CnkVYZ-PiJ2")
        XCTAssertEqual(media.author, "someone")
        XCTAssertEqual(media.caption, "proximity spheres")
        XCTAssertTrue(media.isComplete)
        let item = try XCTUnwrap(media.media.first)
        XCTAssertEqual(item.kind, .photo)
        // The widest tier wins and the rest stay as download alternates.
        XCTAssertEqual(item.url.absoluteString, "https://scontent.cdninstagram.com/large.jpg")
        XCTAssertEqual(item.width, 1080)
        XCTAssertEqual(item.alternateURLs.map(\.absoluteString), ["https://scontent.cdninstagram.com/small.jpg"])
        XCTAssertNotNil(media.postedAt)
    }

    func testSocialResolverParsesVideoPostWithPoster() throws {
        let payload = Data(#"""
        {
          "pk": 3857210379155884400,
          "code": "DWHkGdJiUlw",
          "media_type": 2,
          "video_url": "https://scontent.cdninstagram.com/clip.mp4",
          "thumbnail_url": "https://scontent.cdninstagram.com/poster.jpg",
          "caption_text": "reel caption",
          "user": {"pk": "222222", "username": "creator"}
        }
        """#.utf8)
        let media = try XCTUnwrap(SocialResolver.parseMediaResponse(
            payload,
            sourceURL: URL(string: "https://www.instagram.com/reel/DWHkGdJiUlw/")!
        ))
        XCTAssertEqual(media.author, "creator")
        let item = try XCTUnwrap(media.media.first)
        XCTAssertEqual(item.kind, .video)
        XCTAssertEqual(item.url.absoluteString, "https://scontent.cdninstagram.com/clip.mp4")
        XCTAssertEqual(item.thumbnailURL?.absoluteString, "https://scontent.cdninstagram.com/poster.jpg")
        XCTAssertTrue(media.hasVideo)
    }

    func testSocialResolverKeepsCarouselOrderAndFlagsAMissingSlide() throws {
        let complete = Data(#"""
        {
          "pk": 900,
          "code": "Carousel1",
          "media_type": 8,
          "carousel_media_count": 3,
          "caption_text": "three slides",
          "user": {"pk": "333", "username": "gallery"},
          "resources": [
            {"pk": "901", "media_type": 1, "thumbnail_url": "https://scontent.cdninstagram.com/1.jpg"},
            {"pk": "902", "media_type": 2, "video_url": "https://scontent.cdninstagram.com/2.mp4", "thumbnail_url": "https://scontent.cdninstagram.com/2.jpg"},
            {"pk": "903", "media_type": 1, "thumbnail_url": "https://scontent.cdninstagram.com/3.jpg"}
          ]
        }
        """#.utf8)
        let media = try XCTUnwrap(SocialResolver.parseMediaResponse(
            complete,
            sourceURL: URL(string: "https://www.instagram.com/p/Carousel1/")!
        ))
        XCTAssertTrue(media.isComplete)
        XCTAssertEqual(media.media.map(\.kind), [.photo, .video, .photo])
        XCTAssertEqual(
            media.media.map(\.url.absoluteString),
            [
                "https://scontent.cdninstagram.com/1.jpg",
                "https://scontent.cdninstagram.com/2.mp4",
                "https://scontent.cdninstagram.com/3.jpg"
            ]
        )

        // Instagram advertised three slides but published two, so the archive
        // must not claim to be a complete copy.
        let partial = Data(#"""
        {
          "pk": 900,
          "code": "Carousel1",
          "media_type": 8,
          "carousel_media_count": 3,
          "user": {"pk": "333", "username": "gallery"},
          "resources": [
            {"pk": "901", "media_type": 1, "thumbnail_url": "https://scontent.cdninstagram.com/1.jpg"},
            {"pk": "903", "media_type": 1, "thumbnail_url": "https://scontent.cdninstagram.com/3.jpg"}
          ]
        }
        """#.utf8)
        let gated = try XCTUnwrap(SocialResolver.parseMediaResponse(
            partial,
            sourceURL: URL(string: "https://www.instagram.com/p/Carousel1/")!
        ))
        XCTAssertFalse(gated.isComplete)
        XCTAssertEqual(gated.media.count, 2)
    }

    func testSocialResolverIgnoresErrorPayloads() throws {
        let error = Data(#"{"detail":"Session ID required"}"#.utf8)
        XCTAssertNil(SocialResolver.parseMediaResponse(
            error,
            sourceURL: URL(string: "https://www.instagram.com/p/Whatever/")!
        ))
    }

    @MainActor
    func testInstagramSessionOnlyAcceptsTheRequestedPost() throws {
        let data = Data(#"""
        {"data":{"xdt_api__v1__media__shortcode__web_info":{"items":[{
          "pk":"123", "code":"ABC123", "media_type":1,
          "user":{"username":"private_account"},
          "image_versions2":{"candidates":[{"url":"https://scontent.cdninstagram.com/photo.jpg","width":1080,"height":1080}]}
        }]}}}
        """#.utf8)
        let url = try XCTUnwrap(URL(string: "https://www.instagram.com/p/ABC123/"))
        let result = try XCTUnwrap(InstagramWebSession.parseCapturedResponse(data, code: "ABC123", url: url))
        XCTAssertEqual(result.author, "private_account")
        XCTAssertEqual(result.media.count, 1)
        XCTAssertNil(InstagramWebSession.parseCapturedResponse(data, code: "OTHER", url: url))
        let nested = Data(#"""
        {"data":{"some_new_response":{"post":{"code":"ABC123","pk":"123","media_type":1,
          "user":{"username":"private_account"},
          "image_versions2":{"candidates":[{"url":"https://scontent.cdninstagram.com/photo.jpg","width":1080,"height":1080}]}
        }}}}
        """#.utf8)
        XCTAssertEqual(InstagramWebSession.parseCapturedResponse(nested, code: "ABC123", url: url)?.author, "private_account")
        XCTAssertNil(InstagramWebSession.parseCapturedResponse(nested, code: "OTHER", url: url))
    }

    func testSocialResolverParsesPrivateApiItemsEnvelope() throws {
        // Shape returned by Instagram's private media endpoint, which the
        // resolver forwards verbatim.
        let payload = Data(#"""
        {
          "num_results": 1,
          "items": [{
            "pk": 3018631686377054838,
            "code": "CnkVYZ-PiJ2",
            "taken_at": 1674072000,
            "media_type": 8,
            "carousel_media_count": 2,
            "caption": {"text": "I know you noticed I've changed."},
            "user": {"pk": "283368048", "username": "cocoahon3y", "profile_pic_url": "https://scontent.cdninstagram.com/a.jpg"},
            "carousel_media": [
              {
                "pk": "1", "media_type": 1,
                "image_versions2": {"candidates": [
                  {"url": "https://scontent.cdninstagram.com/1a.jpg", "width": 640, "height": 800},
                  {"url": "https://scontent.cdninstagram.com/1b.jpg", "width": 1080, "height": 1350}
                ]}
              },
              {
                "pk": "2", "media_type": 2,
                "image_versions2": {"candidates": [
                  {"url": "https://scontent.cdninstagram.com/2poster.jpg", "width": 640, "height": 800}
                ]},
                "video_versions": [
                  {"url": "https://scontent.cdninstagram.com/2small.mp4", "width": 480, "height": 600},
                  {"url": "https://scontent.cdninstagram.com/2large.mp4", "width": 1080, "height": 1350}
                ]
              }
            ]
          }]
        }
        """#.utf8)
        let media = try XCTUnwrap(SocialResolver.parseMediaResponse(
            payload,
            sourceURL: URL(string: "https://www.instagram.com/p/CnkVYZ-PiJ2/")!
        ))
        XCTAssertEqual(media.postID, "CnkVYZ-PiJ2")
        XCTAssertEqual(media.author, "cocoahon3y")
        XCTAssertEqual(media.caption, "I know you noticed I've changed.")
        XCTAssertEqual(media.media.map(\.kind), [.photo, .video])
        XCTAssertEqual(media.media[0].url.absoluteString, "https://scontent.cdninstagram.com/1b.jpg")
        // The widest video rendition is chosen, with the poster alongside it.
        XCTAssertEqual(media.media[1].url.absoluteString, "https://scontent.cdninstagram.com/2large.mp4")
        XCTAssertEqual(media.media[1].thumbnailURL?.absoluteString, "https://scontent.cdninstagram.com/2poster.jpg")
        XCTAssertTrue(media.isComplete)
        XCTAssertNotNil(media.postedAt)
    }

    func testSocialResolverNeedsBothURLAndKeyAndAnEmptyURLOptsOut() {
        let key = SocialResolver.baseURLDefaultsKey
        let previous = UserDefaults.standard.string(forKey: key)
        defer {
            if let previous { UserDefaults.standard.set(previous, forKey: key) }
            else { UserDefaults.standard.removeObject(forKey: key) }
        }

        // Absent key falls back to the prefilled resolver, but a URL alone is
        // never enough — without an access key nothing is configured.
        UserDefaults.standard.removeObject(forKey: key)
        XCTAssertEqual(SocialResolver.baseURL?.absoluteString, SocialResolver.defaultBaseURL)
        XCTAssertFalse(SocialResolver.isConfigured)

        // Clearing the field opts out entirely.
        UserDefaults.standard.set("", forKey: key)
        XCTAssertNil(SocialResolver.baseURL)
        XCTAssertFalse(SocialResolver.isConfigured)
    }

    func testInstagramUnavailabilityClassifiesResolverFixableGates() {
        let gated = Data(#"{"message":"geoblock_required","gating_type":"unappealable"}"#.utf8)
        XCTAssertEqual(
            InstagramMediaService.unavailability(fromOEmbed: gated, statusCode: 400),
            .regionOrAge
        )
        XCTAssertTrue(InstagramMediaService.unavailability(fromOEmbed: gated, statusCode: 400)!
            .isArchiveableWithResolver)

        let withheld = Data(#"{"version":"1.0","thumbnail_url":"https://scontent.cdninstagram.com/p.jpg"}"#.utf8)
        XCTAssertEqual(
            InstagramMediaService.unavailability(fromOEmbed: withheld, statusCode: 200),
            .mediaWithheld
        )

        // A deleted post or a rate limit is not something a session can fix.
        let deleted = Data(#"{"message":"No Media Match"}"#.utf8)
        XCTAssertFalse(InstagramMediaService.unavailability(fromOEmbed: deleted, statusCode: 404)!
            .isArchiveableWithResolver)
        let throttled = Data(#"{"message":"rate limit"}"#.utf8)
        XCTAssertFalse(InstagramMediaService.unavailability(fromOEmbed: throttled, statusCode: 429)!
            .isArchiveableWithResolver)
    }

    func testTumblrLoginWallIsRecognisedAndNotArchivedAsThePost() throws {
        let postURL = URL(string: "https://example.tumblr.com/post/123456/some-post")!

        XCTAssertTrue(TumblrMediaService.isLoginWall(
            html: "You’ll need to be on Tumblr to see this particular blog",
            url: postURL
        ))

        // A real post page is not a wall, however it is shaped.
        let post = #"""
        <html><head><meta property="og:title" content="A post"></head>
        <body><img src="https://64.media.tumblr.com/abc123/tumblr_xyz.jpg"></body></html>
        """#
        XCTAssertFalse(TumblrMediaService.isLoginWall(html: post, url: postURL))
        XCTAssertNotNil(TumblrMediaService.parseHTML(post, fallbackURL: postURL))

        // Tumblr answers a logged-out visitor with its login screen, which
        // carries this marker and would otherwise be scraped as the post text.
        let wall = #"""
        <html><body><form id="login_form" action="/login"><input name="password"></form>
        <script>window.__data = {"error":"login_required"};</script></body></html>
        """#
        XCTAssertTrue(TumblrMediaService.isLoginWall(html: wall, url: postURL))

        // A redirect that lands on the login path is a wall even when the body
        // carries none of the markers.
        XCTAssertTrue(TumblrMediaService.isLoginWall(
            html: "<html><body>Sign in</body></html>",
            url: URL(string: "https://www.tumblr.com/login")!
        ))

        // An unrelated page on a tumblr.com host is not treated as a wall.
        XCTAssertFalse(TumblrMediaService.isLoginWall(
            html: "<html><body>hello</body></html>",
            url: URL(string: "https://www.tumblr.com/dashboard")!
        ))

        // The wall is recognised by its leading path component, so a post whose
        // slug merely contains the word "login" still archives.
        XCTAssertTrue(TumblrMediaService.isLoginWall(
            html: "<html><body>Sign in</body></html>",
            url: URL(string: "https://www.tumblr.com/login_required/prettyandmean")!
        ))
        XCTAssertFalse(TumblrMediaService.isLoginWall(
            html: #"<html><body><img src="https://64.media.tumblr.com/a/tumblr_x.jpg"></body></html>"#,
            url: URL(string: "https://example.tumblr.com/post/123/login-required-tips")!
        ))
    }

    func testResolverReceivesDecodedStoryAndHighlightURLs() throws {
        let highlight = InstagramMediaService.link(from: try XCTUnwrap(URL(
            string: "https://www.instagram.com/s/aGlnaGxpZ2h0OjE3OTI3NzQ4MTIxNzA5ODI0?obrf=ZDd0N3l5ODdrYWdw"
        )))
        XCTAssertEqual(
            InstagramMediaService.resolverRequestURL(for: highlight).absoluteString,
            "https://www.instagram.com/stories/highlights/17927748121709824/"
        )
        let story = InstagramMediaService.link(from: try XCTUnwrap(URL(
            string: "https://www.instagram.com/stories/someone/4005687062296331746?utm_source=ig_story_item_share"
        )))
        XCTAssertEqual(
            InstagramMediaService.resolverRequestURL(for: story).absoluteString,
            "https://www.instagram.com/stories/someone/4005687062296331746/"
        )
        let post = InstagramMediaService.link(from: try XCTUnwrap(URL(string: "https://www.instagram.com/p/C537TSQubIc/")))
        XCTAssertEqual(InstagramMediaService.resolverRequestURL(for: post).absoluteString, "https://www.instagram.com/p/C537TSQubIc/")
    }

    func testHighlightLinkNamesSingleStoryWithUserSuffixedMediaID() throws {
        let link = InstagramMediaService.link(from: try XCTUnwrap(URL(
            string: "https://www.instagram.com/stories/highlights/17927748121709824/?story_media_id=3670243527834196827_12345&igsh=x"
        )))
        XCTAssertEqual(link.storyMediaID, "3670243527834196827")
    }
}
