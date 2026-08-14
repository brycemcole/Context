import XCTest
@testable import VaultApp

final class SocialPostArchiveTests: XCTestCase {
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
            "https://photoblog.tumblr.com/post/123456789/post-title"
        ]
        for rawURL in urls {
            XCTAssertTrue(ShareAttachmentPolicy.isArchivablePostURL(try XCTUnwrap(URL(string: rawURL))), rawURL)
        }
        XCTAssertFalse(ShareAttachmentPolicy.isArchivablePostURL(try XCTUnwrap(URL(string: "https://www.instagram.com/example/"))))
        XCTAssertFalse(ShareAttachmentPolicy.isArchivablePostURL(try XCTUnwrap(URL(string: "https://gofile.io/d/example"))))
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

    func testContextPostArchiveRoundTripsTextAuthorAndEveryMediaFile() throws {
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
}
