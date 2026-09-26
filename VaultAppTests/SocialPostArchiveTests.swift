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
        XCTAssertTrue(InstagramMediaService.satisfiesMediaRequirement(post, for: sourceURL))
        XCTAssertFalse(InstagramMediaService.satisfiesMediaRequirement(post, for: sourceURL, requiresVideo: true))
        XCTAssertTrue(InstagramMediaService.isVideoPostURL(sourceURL))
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
}
