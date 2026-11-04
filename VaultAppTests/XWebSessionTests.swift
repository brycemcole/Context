import JavaScriptCore
import WebKit
import UIKit
import XCTest
import Testing
@testable import VaultApp

@MainActor
struct XRelatedMediaCacheTests {
    @Test func reopeningPostRestoresResultsWithoutNavigation() {
        let cache = XRelatedMediaCache()
        let url = URL(string: "https://x.com/first_author/status/111")!
        let original = XWebSession(relatedCache: cache, pageLoader: { _ in throw URLError(.notConnectedToInternet) })
        #expect(!original.restoreRelated(url))
        original.merge(XMediaBrowser.fixturePosts)
        original.stopLoading()
        let session = XWebSession(relatedCache: cache, pageLoader: { _ in throw URLError(.notConnectedToInternet) })
        #expect(session.openRelated(URL(string: "https://twitter.com/other/status/111?ref=test")!))
        #expect(session.posts == XMediaBrowser.fixturePosts)
        #expect(!session.isLoading)
        #expect(session.webView.url == nil)
        session.stopLoading()
        let reopened = XWebSession(relatedCache: cache, pageLoader: { _ in throw URLError(.notConnectedToInternet) })
        #expect(reopened.openRelated(url))
        #expect(reopened.posts == session.posts)
        #expect(reopened.webView.url == nil)
        cache.clear()
        original.merge(XMediaBrowser.fixturePosts)
        #expect(cache.snapshot(for: "111") == nil)
    }

    @Test func authorFallbackAndExplicitPaginationPreserveCachedPosts() {
        let cache = XRelatedMediaCache()
        cache.store(XMediaBrowser.fixturePosts, route: .search("from:first_author"), for: "111")
        let session = XWebSession(relatedCache: cache, pageLoader: { _ in throw URLError(.notConnectedToInternet) })
        #expect(session.openRelated(URL(string: "https://x.com/first_author/status/111")!))
        #expect(session.route == .search("from:first_author"))
        session.loadMore()
        #expect(session.isLoading)
        #expect(session.posts == XMediaBrowser.fixturePosts)
        session.stopLoading()
    }

    @Test func boundsExpiryAndInvalidation() {
        let cache = XRelatedMediaCache()
        let now = Date()
        for id in 0..<32 { cache.store(XMediaBrowser.fixturePosts, route: .search("fixture"), for: String(id), now: now) }
        #expect(cache.snapshot(for: "0", now: now) != nil)
        cache.store(XMediaBrowser.fixturePosts, route: .search("fixture"), for: "32", now: now)
        #expect(cache.snapshot(for: "1", now: now) == nil)
        #expect(cache.snapshot(for: "0", now: now) != nil)
        #expect(cache.snapshot(for: "0", now: now.addingTimeInterval(6 * 60 * 60)) == nil)
        cache.store(Array(repeating: XMediaBrowser.fixturePosts[0], count: 300), route: .search("fixture"), for: "large")
        #expect(cache.snapshot(for: "large")?.posts.count == 200)
        let generation = cache.generation
        cache.clear()
        #expect(cache.generation != generation)
        #expect(cache.snapshot(for: "large") == nil)
    }
}

@MainActor
final class XWebSessionTests: XCTestCase {
    func testPaginationAdvancesDuringTwoRealArchiveImportsWithWebPageUnavailable() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (_, key, manifest, _) = try VaultStore.createVault(in: root)
        let model = VaultViewModel(testFolderURL: root, key: key, manifest: manifest)
        let payloads = try [makeArchivePayload(id: "111", root: root), makeArchivePayload(id: "112", root: root)]
        let server = XPageTestServer()
        let session = XWebSession(pageLoader: { try await server.load($0) })
        let page = XWebPageRequest(url: "https://x.com/i/api/graphql/current/Bookmarks?variables=%7B%22count%22:20%7D&features=keep-me",
                                  headers: ["x-fixture": "kept"], cursor: "page-two")
        session.merge([XMediaBrowser.fixturePosts[0]], nextPage: page)
        session.webView.stopLoading()
        session.loadMore()
        XCTAssertTrue(session.isLoadingMore)
        async let first = model.importPayloads([payloads[0]])
        async let second = model.importPayloads([payloads[1]])
        let imported = await (first, second)
        XCTAssertTrue(imported.0)
        XCTAssertTrue(imported.1)
        for _ in 0..<60 where session.isLoadingMore { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertEqual(Set(session.posts.map(\.id)), ["111", "222"])
        XCTAssertEqual(session.nextPage?.cursor, "page-three")
        XCTAssertNil(session.paginationMessage)
        session.loadMore()
        for _ in 0..<60 where session.isLoadingMore { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertEqual(Set(session.posts.map(\.id)), ["111", "222", "333"])
        XCTAssertEqual(model.manifest.entries.filter(\.isSocialPostArchive).count, 2)
        let cursors = await server.cursors
        XCTAssertEqual(cursors, ["page-two", "page-three"])
    }

    func testNativePaginationFailureKeepsCursorForRetryAfterArchive() async throws {
        let server = XPageTestServer(failFirst: true)
        let session = XWebSession(pageLoader: { try await server.load($0) })
        let page = XWebPageRequest(url: "https://x.com/i/api/graphql/current/Bookmarks?variables=%7B%7D", headers: [:], cursor: "page-two")
        session.merge([XMediaBrowser.fixturePosts[0]], nextPage: page)
        session.loadMore()
        for _ in 0..<60 where session.isLoadingMore { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertEqual(session.nextPage?.cursor, "page-two")
        XCTAssertNotNil(session.paginationMessage)
        session.loadMore()
        for _ in 0..<60 where session.isLoadingMore { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertTrue(session.posts.contains { $0.id == "222" })
        XCTAssertNil(session.paginationMessage)
        let cursors = await server.cursors
        XCTAssertEqual(cursors, ["page-two", "page-two"])
    }

    func testBookmarksContinuePast105MediaAnd600PostsAcrossSparsePages() async throws {
        let server = XSparseBookmarkServer()
        let session = XWebSession(pageInterval: .zero, pageLoader: { try await server.load($0) })
        let initial = (1...600).map { index in
            XWebPost(id: String(index), author: "Example", handle: "example", text: "Bookmark", avatar: nil, date: nil,
                media: index <= 105 ? [.init(kind: "photo", url: URL(string: "https://pbs.twimg.com/media/initial-\(index).jpg")!,
                                             thumbnail: nil, width: nil, height: nil)] : [])
        }
        session.merge(initial, nextPage: .init(url: "https://x.com/i/api/graphql/current/Bookmarks?variables=%7B%7D", headers: [:], cursor: "1"))
        XCTAssertEqual(XGalleryItem.items(from: session.posts).count, 105)
        session.loadMore()
        for _ in 0..<300 where session.isLoadingMore { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertFalse(session.isLoadingMore)
        XCTAssertEqual(XGalleryItem.items(from: session.posts).count, 106)
        XCTAssertTrue(session.posts.contains { $0.id == "706" })
        XCTAssertEqual(session.nextPage?.cursor, "7")
        XCTAssertNil(session.paginationMessage)
        let cursors = await server.cursors
        XCTAssertEqual(cursors, ["1", "2", "3", "4", "5", "6"])
        for _ in 7...40 {
            session.loadMore()
            for _ in 0..<60 where session.isLoadingMore { try await Task.sleep(for: .milliseconds(10)) }
        }
        XCTAssertEqual(XGalleryItem.items(from: session.posts).count, 140)
        XCTAssertNil(session.nextPage)
        session.merge([], nextPage: .init(url: "https://x.com/i/api/graphql/current/Bookmarks?variables=%7B%7D", headers: [:], cursor: "1"))
        XCTAssertNil(session.nextPage, "A late web response must not reopen an exhausted timeline")
        session.loadMore()
        XCTAssertFalse(session.isLoadingMore)
        let allCursors = await server.cursors
        XCTAssertEqual(allCursors, (1...40).map(String.init))
    }

    func testLateWebCaptureCannotRewindNativePagination() async throws {
        let server = XPageTestServer()
        let session = XWebSession(pageLoader: { try await server.load($0) })
        let initial = XWebPageRequest(url: "https://x.com/i/api/graphql/current/Bookmarks?variables=%7B%7D", headers: [:], cursor: "page-two")
        session.merge([XMediaBrowser.fixturePosts[0]], nextPage: initial)
        session.loadMore()
        session.merge([], nextPage: initial)
        for _ in 0..<60 where session.isLoadingMore { try await Task.sleep(for: .milliseconds(50)) }
        session.merge([XMediaBrowser.fixturePosts[0]], nextPage: initial)
        XCTAssertEqual(session.nextPage?.cursor, "page-three")
        session.loadMore()
        for _ in 0..<60 where session.isLoadingMore { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertTrue(session.posts.contains { $0.id == "333" })
        XCTAssertNil(session.paginationMessage)
        let cursors = await server.cursors
        XCTAssertEqual(cursors, ["page-two", "page-three"])
    }

    func testBookmarkBottomEntrySuppliesCursorWithoutCursorType() throws {
        let data = Data(#"{"data":{"timeline":{"instructions":[{"entries":[{"entryId":"cursor-bottom-0","content":{"value":"next-bookmarks"}}]}]}}}"#.utf8)
        let page = try XWebPage.parse(data)
        XCTAssertTrue(page.hasTimeline)
        XCTAssertEqual(page.cursor, "next-bookmarks")
    }

    func testRateLimitPreservesBookmarkCursorForRetry() async throws {
        let server = XPageTestServer(failFirst: true, failureStatus: 429)
        let session = XWebSession(pageInterval: .zero, pageLoader: { try await server.load($0) })
        let page = XWebPageRequest(url: "https://x.com/i/api/graphql/current/Bookmarks?variables=%7B%7D", headers: [:], cursor: "page-two")
        session.merge([XMediaBrowser.fixturePosts[0]], nextPage: page)
        session.loadMore()
        for _ in 0..<60 where session.isLoadingMore { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertTrue(session.paginationMessage?.contains("limiting requests") == true)
        XCTAssertEqual(session.nextPage?.cursor, "page-two")
        session.loadMore()
        for _ in 0..<60 where session.isLoadingMore { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertEqual(session.nextPage?.cursor, "page-three")
        XCTAssertTrue(session.posts.contains { $0.id == "222" })
        XCTAssertNil(session.paginationMessage)
    }

    func testHideRetweetsFiltersBeforeDeduplicatingAndKeepsOriginals() {
        let original = XMediaBrowser.fixturePosts[0]
        let repost = XWebPost(id: "444", author: "Reposter", handle: "reposter", text: "", avatar: nil, date: nil,
                              media: original.media, isRetweet: true)
        XCTAssertEqual(XGalleryItem.items(from: [repost, original]).first?.post.id, "444")
        XCTAssertEqual(XGalleryItem.items(from: [repost, original], includeRetweets: false).map(\.post.id), ["111"])
        XCTAssertTrue(XGalleryItem.items(from: [repost], includeRetweets: false).isEmpty)
    }

    func testHideRetweetsContinuesLoadingUntilOriginalMediaArrives() async throws {
        let server = XSparseBookmarkServer(retweetFirstMedia: true)
        let session = XWebSession(pageInterval: .zero, pageLoader: { try await server.load($0) })
        session.merge([XMediaBrowser.fixturePosts[0]], nextPage: .init(
            url: "https://x.com/i/api/graphql/current/Bookmarks?variables=%7B%7D", headers: [:], cursor: "6"))
        session.loadMore(includeRetweets: false)
        for _ in 0..<100 where session.isLoadingMore { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(session.posts.filter { ["706", "1706"].contains($0.id) }.allSatisfy { $0.isRetweet == true })
        XCTAssertEqual(XGalleryItem.items(from: session.posts, includeRetweets: false).map(\.post.id), ["111", "707"])
        XCTAssertNil(session.paginationMessage)
        let cursors = await server.cursors
        XCTAssertEqual(cursors, ["6", "7"])
    }

    func testBookmarkCursorIgnoresNestedTimelinesAndHonorsTermination() throws {
        let root: [String: Any] = ["data": ["bookmark_timeline_v2": ["timeline": ["instructions": [["entries": [
            ["entryId": "tweet-1", "content": ["nested": ["instructions": [["entries": [
                ["content": ["cursorType": "Bottom", "value": "wrong-cursor"]]
            ]]]]]],
            ["entryId": "cursor-bottom-0", "content": ["cursorType": "Bottom", "value": "bookmark-cursor"]]
        ]]]]]]]
        let data = try JSONSerialization.data(withJSONObject: root)
        for _ in 0..<20 { XCTAssertEqual(try XWebPage.parse(data).cursor, "bookmark-cursor") }
        let terminated = Data(#"{"data":{"timeline":{"instructions":[{"entries":[{"content":{"cursorType":"Bottom","value":"old-cursor"}}]},{"type":"TimelineTerminateTimeline","direction":"Bottom"}]}}}"#.utf8)
        XCTAssertNil(try XWebPage.parse(terminated).cursor)
    }

    func testRepeatedBookmarkPageRecoversThroughWebViewWithoutDiscarding105Items() async throws {
        let server = XRepeatedBookmarkServer()
        let session = XWebSession(pageInterval: .zero, pageLoader: { try await server.load($0) })
        let posts = (1...105).map { index in
            XWebPost(id: String(index), author: "Example", handle: "example", text: "Bookmark", avatar: nil, date: nil,
                media: [.init(kind: "photo", url: URL(string: "https://pbs.twimg.com/media/initial-\(index).jpg")!, thumbnail: nil, width: nil, height: nil)])
        }
        let browserBody = try await server.body(cursor: "next-native", id: "106")
        let encodedBody = try String(decoding: JSONSerialization.data(withJSONObject: String(decoding: browserBody, as: UTF8.self), options: [.fragmentsAllowed]), as: UTF8.self)
        session.webView.loadHTMLString("<script>window.recoveryCalls=[];window.__contextXReadPage=async page=>{recoveryCalls.push(page.cursor);return {status:200,body:" + encodedBody + "};};</script>", baseURL: URL(string: "https://x.com/i/bookmarks"))
        for _ in 0..<60 {
            if (try? await session.webView.evaluateJavaScript("typeof window.__contextXReadPage === 'function'")) as? Bool == true { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        session.merge(posts, nextPage: .init(url: "https://x.com/i/api/graphql/current/Bookmarks?variables=%7B%7D", headers: [:], cursor: "stalled"))
        session.loadMore()
        for _ in 0..<100 where session.isLoadingMore { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertFalse(session.isLoadingMore)
        XCTAssertEqual(XGalleryItem.items(from: session.posts).count, 106)
        XCTAssertEqual(session.nextPage?.cursor, "next-native")
        XCTAssertNil(session.paginationMessage)
        let recoveredCursors = try await session.webView.evaluateJavaScript("recoveryCalls") as? [String]
        XCTAssertEqual(recoveredCursors, ["stalled"])
        session.loadMore()
        for _ in 0..<100 where session.isLoadingMore { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(XGalleryItem.items(from: session.posts).count, 107)
        let nativeCursors = await server.cursors
        XCTAssertEqual(nativeCursors, ["stalled", "next-native"])
        let stalledBody = try await server.body(cursor: "next-after", id: "107")
        let stalledLiteral = try String(decoding: JSONSerialization.data(withJSONObject: String(decoding: stalledBody, as: UTF8.self), options: [.fragmentsAllowed]), as: UTF8.self)
        _ = try await session.webView.evaluateJavaScript("window.__contextXReadPage=async page=>{recoveryCalls.push(page.cursor);return {status:200,body:" + stalledLiteral + "};};true;")
        for _ in 0..<2 {
            session.loadMore()
            for _ in 0..<100 where session.isLoadingMore { try await Task.sleep(for: .milliseconds(20)) }
            XCTAssertFalse(session.isLoadingMore)
            XCTAssertEqual(XGalleryItem.items(from: session.posts).count, 107)
            XCTAssertEqual(session.nextPage?.cursor, "next-after")
            XCTAssertTrue(session.paginationMessage?.contains("not returning older posts") == true)
        }
        let allRecoveries = try await session.webView.evaluateJavaScript("recoveryCalls") as? [String]
        XCTAssertEqual(allRecoveries, ["stalled", "next-after", "next-after"])
    }

    func testNativeCursorEncodingSurvivesFormQueryDecoding() throws {
        let cursor = "HBa+next/older=="
        let page = XWebPageRequest(url: "https://x.com/i/api/graphql/current/Bookmarks?features=%7B%22flag%22%3Atrue%7D&variables=%7B%22count%22%3A20%2C%22rawQuery%22%3A%22cats+dogs%22%7D", headers: [:], cursor: cursor)
        let url = try XCTUnwrap(page.nextURL)
        let encodedQuery = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedQuery)
        let value = try XCTUnwrap(encodedQuery.split(separator: "&").first { $0.hasPrefix("variables=") })
        let formValue = try XCTUnwrap(String(value.dropFirst("variables=".count)).replacingOccurrences(of: "+", with: " ").removingPercentEncoding)
        let variables = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(formValue.utf8)) as? [String: Any])
        XCTAssertEqual(variables["cursor"] as? String, cursor)
        XCTAssertEqual(variables["count"] as? Int, 20)
        XCTAssertEqual(variables["rawQuery"] as? String, "cats dogs")
        XCTAssertFalse(encodedQuery.contains("+"), "Form decoding must not turn cursor bytes into spaces")
    }

    func testRelatedMediaCaptureExcludesSeedAndRepliesAndTheirCursor() throws {
        let context = try XCTUnwrap(JSContext())
        context.evaluateScript(#"""
        var captured=[];
        var document={addEventListener:function(){}};
        var location={hostname:'x.com',href:'https://x.com/seed/status/111'};
        var window={__contextXRelatedMode:true,webkit:{messageHandlers:{contextX:{postMessage:s=>captured.push(s)}}},fetch:function(){}};
        function URL(value){this.hostname='x.com';this.pathname=value;}
        function XMLHttpRequest(){}
        XMLHttpRequest.prototype.open=function(){};
        XMLHttpRequest.prototype.addEventListener=function(name,callback){this.callback=callback;};
        function tweet(id){return {rest_id:id,core:{user_results:{result:{legacy:{screen_name:'author',name:'Author'}}}},legacy:{full_text:'Post',entities:{media:[{type:'photo',id_str:id,media_url_https:'https://pbs.twimg.com/media/'+id+'.jpg'}]}}};}
        var body={data:{threaded_conversation_with_injections_v2:{instructions:[{entries:[
          {entryId:'tweet-111',content:{itemContent:{tweet_results:{result:tweet('111')}}}},
          {entryId:'conversationthread-555',content:{items:[{item:{itemContent:{tweet_results:{result:tweet('555')}}}}]}},
          {entryId:'tweetdetailrelatedtweets-222',content:{itemContent:{tweet_results:{result:tweet('222')}}}},
          {entryId:'cursor-bottom-0',content:{cursorType:'Bottom',value:'replies-only'}}
        ]}]}}};
        """#)
        context.evaluateScript(XWebSession.captureScript)
        context.evaluateScript("var request=new XMLHttpRequest();request.open('GET','/i/api/graphql/current/TweetDetail');request.responseText=JSON.stringify(body);request.callback();")
        XCTAssertNil(context.exception)
        let raw = try XCTUnwrap(context.evaluateScript("captured[0]")?.toString())
        let envelope = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any])
        let capturedPosts = try JSONDecoder().decode([XWebPost].self, from: JSONSerialization.data(withJSONObject: envelope["posts"]!))
        XCTAssertEqual(capturedPosts.map(\.id), ["222"])
        XCTAssertTrue(envelope["nextPage"] is NSNull)
        let response = try XCTUnwrap(context.evaluateScript("request.responseText")?.toString())
        let native = try XWebPage.parse(Data(response.utf8), relatedOnly: true)
        XCTAssertEqual(native.posts, capturedPosts)
        XCTAssertNil(native.cursor)
    }

    func testPhotoOnlyProfileParsesCompactMediaWithoutTweetAuthorOrText() throws {
        let data = Data(#"{"data":{"user":{"result":{"rest_id":"999","legacy":{"screen_name":"photos_only","name":"Photos"},"timeline":{"timeline":{"instructions":[{"entries":[{"content":{"items":[{"item":{"itemContent":{"tweet_results":{"result":{"rest_id":"900","legacy":{"entities":{"media":[{"media_url_https":"https://pbs.twimg.com/media/photo-only.jpg","id_str":"photo-900"}]}}}}}}}]}}]}]}}}}}}"#.utf8)
        let page = try XWebPage.parse(data, profileHandle: "photos_only")
        XCTAssertEqual(page.posts.map(\.id), ["900"])
        XCTAssertEqual(page.posts.first?.handle, "photos_only")
        XCTAssertEqual(page.posts.first?.media.map(\.kind), ["photo"])
        XCTAssertEqual(page.posts.first?.incompleteMedia, true)
    }

    func testProfileRoutesUseMediaTabPhotoAndVideoFilters() {
        XCTAssertEqual(XWebRoute.profile("photos_and_vids").url.absoluteString, "https://x.com/photos_and_vids/media?filter=photo")
        XCTAssertEqual(XWebRoute.profileVideos("photos_and_vids").url.absoluteString, "https://x.com/photos_and_vids/media")
        XCTAssertEqual(XWebRoute.profileVideos("someone").profileHandle, "someone")
        XCTAssertNil(XWebRoute.timeline.profileHandle)
    }

    func testProfileFollowsPhotoTimelineCursorWhenFirstPageHasNoMedia() async throws {
        let session = XWebSession(pageInterval: .zero, pageLoader: { request in
            let body = await XMediaBrowser.fixtureProfileFeed(url: XWebRoute.profile("mixed_author").url)
            return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        })
        session.open(.profile("mixed_author"))
        session.webView.stopLoading()
        let text = XWebPost(id: "100", author: "Mixed Author", handle: "mixed_author", text: "Recent text post", avatar: nil, date: nil, media: [])
        session.merge([text], nextPage: .init(url: "https://x.com/i/api/graphql/current/UserPhotoTimeline?variables=%7B%22userId%22%3A%221234%22%7D", headers: [:], cursor: "older-media"))
        for _ in 0..<100 where session.isLoadingMore { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(XGalleryItem.items(from: session.posts).map(\.media.kind), ["photo"])
        XCTAssertNil(session.paginationMessage)
    }

    func testProfileFollowsCursorOnlyFirstPageThatArrivesWhileLoading() async throws {
        let session = XWebSession(pageInterval: .zero, pageLoader: { request in
            let body = await XMediaBrowser.fixtureProfileFeed(url: XWebRoute.profile("mixed_author").url)
            return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        })
        session.open(.profile("mixed_author"))
        XCTAssertTrue(session.isLoading)
        session.merge([], nextPage: .init(url: "https://x.com/i/api/graphql/current/UserPhotoTimeline?variables=%7B%7D", headers: [:], cursor: "first-real-page"))
        XCTAssertFalse(session.isLoadingMore)
        session.webView.stopLoading()
        session.webView(session.webView, didFinish: nil)
        for _ in 0..<100 where session.isLoadingMore || XGalleryItem.items(from: session.posts).isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(XGalleryItem.items(from: session.posts).map(\.media.kind), ["photo"])
    }

    func testHideRetweetsOnProfileExcludesOtherAuthorsReplies() {
        let own = XWebPost(id: "1", author: "Me", handle: "Example", text: "", avatar: nil, date: nil,
                           media: [.init(kind: "photo", url: URL(string: "https://pbs.twimg.com/media/own.jpg")!, thumbnail: nil, width: nil, height: nil)])
        let reply = XWebPost(id: "2", author: "Other", handle: "other", text: "", avatar: nil, date: nil,
                             media: [.init(kind: "photo", url: URL(string: "https://pbs.twimg.com/media/reply.jpg")!, thumbnail: nil, width: nil, height: nil)])
        XCTAssertEqual(XGalleryItem.items(from: [own, reply], includeRetweets: false, profileHandle: "example").map(\.post.id), ["1"])
        XCTAssertEqual(XGalleryItem.items(from: [own, reply], includeRetweets: true, profileHandle: "example").map(\.post.id), ["1", "2"])
        XCTAssertEqual(XGalleryItem.items(from: [own, reply], includeRetweets: false).map(\.post.id), ["1", "2"])
    }

    func testProfileCaptureAcceptsPhotoAndVideoTimelines() throws {
        for operation in ["UserPhotoTimeline", "UserVideoTimeline", "UserTweetsAndReplies", "SearchTimeline"] {
            let context = try XCTUnwrap(JSContext())
            context.evaluateScript(#"""
            var captured=[];
            var document={addEventListener:function(){}};
            var location={hostname:'x.com',href:'https://x.com/example/media'};
            var window={__contextXProfileHandle:'example',webkit:{messageHandlers:{contextX:{postMessage:s=>captured.push(s)}}},fetch:function(){}};
            function URL(value){this.hostname='x.com';this.pathname=value;this.href='https://x.com'+value;}
            function Headers(){this.entries=function(){return [];};}
            function XMLHttpRequest(){}
            XMLHttpRequest.prototype.open=function(){};
            XMLHttpRequest.prototype.addEventListener=function(name,callback){this.callback=callback;};
            var body={data:{user:{result:{timeline:{timeline:{instructions:[{entries:[{content:{itemContent:{tweet_results:{result:{rest_id:'7',core:{user_results:{result:{legacy:{screen_name:'example',name:'Example'}}}},legacy:{full_text:'Post',extended_entities:{media:[{type:'photo',id_str:'7',media_url_https:'https://pbs.twimg.com/media/7.jpg'}]}}}}}}}]}]}}}}}};
            """#)
            context.evaluateScript(XWebSession.captureScript)
            context.evaluateScript("var request=new XMLHttpRequest();request.open('GET','/i/api/graphql/current/\(operation)');request.responseText=JSON.stringify(body);request.callback();")
            XCTAssertNil(context.exception)
            let count = context.evaluateScript("captured.length")?.toInt32()
            XCTAssertEqual(count, operation == "SearchTimeline" ? 0 : 1, operation)
        }
    }

    func testOlderProfileSearchUsesExactPostBoundaryAndIgnoresPinsRepostsAndOtherAuthors() throws {
        func post(_ id: String, handle: String = "example", pinned: Bool = false, retweet: Bool = false) -> XWebPost {
            XWebPost(id: id, author: handle, handle: handle, text: "", avatar: nil, date: nil, media: [], isRetweet: retweet, isPinned: pinned)
        }
        let posts = [post("1900000000000000100"), post("1900000000000000000"), post("10", pinned: true), post("20", retweet: true), post("30", handle: "other_author")]
        let url = try XCTUnwrap(XWebSession.olderProfileSearchURL(handle: "example", posts: posts))
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
        XCTAssertEqual(query?.first { $0.name == "q" }?.value, "from:example filter:images max_id:1899999999999999999")
        let videos = try XCTUnwrap(XWebSession.olderProfileSearchURL(handle: "example", posts: posts, videos: true))
        XCTAssertEqual(URLComponents(url: videos, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "q" }?.value,
                       "from:example filter:videos max_id:1899999999999999999")
        XCTAssertEqual(query?.first { $0.name == "f" }?.value, "live")
        XCTAssertNil(XWebSession.olderProfileSearchURL(handle: "bad/user", posts: posts))
    }

    func testOlderProfileSearchPreservesGalleryAndStartsIndependentPagination() async throws {
        let server = XPageTestServer()
        let session = XWebSession(pageInterval: .zero, pageLoader: { try await server.load($0) })
        session.open(.profile("first_author")); session.webView.stopLoading()
        let initial = XMediaBrowser.fixturePosts[0]
        session.merge([initial], nextPage: .init(url: "https://x.com/i/api/graphql/current/UserTweets?variables=%7B%7D", headers: [:], cursor: "profile-cursor"))
        session.searchOlderProfileMedia()
        session.webView.stopLoading()
        XCTAssertEqual(session.route, .profile("first_author"))
        XCTAssertEqual(session.posts, [initial])
        XCTAssertNil(session.nextPage, "The profile cursor must not be reused for search")
        let scripts = session.webView.configuration.userContentController.userScripts.map(\.source).joined()
        XCTAssertTrue(scripts.contains("window.__contextXProfileSearch = true"))
        XCTAssertTrue(scripts.contains("window.__contextXProfileHandle = \"first_author\""))
        session.merge([], nextPage: .init(url: "https://x.com/i/api/graphql/current/SearchTimeline?variables=%7B%22rawQuery%22%3A%22from%3Afirst_author%20filter%3Amedia%20max_id%3A110%22%7D", headers: [:], cursor: "page-two"))
        // A completed search capture, including an empty first page, unblocks its next cursor.
        session.webView(session.webView, didFinish: nil)
        session.loadMore()
        for _ in 0..<100 where session.isLoadingMore { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(session.posts.contains { $0.id == initial.id })
        XCTAssertTrue(session.posts.contains { $0.id == "222" })
        XCTAssertEqual(session.nextPage?.cursor, "page-three")
        XCTAssertNil(session.paginationMessage)
        let cursors = await server.cursors
        XCTAssertEqual(cursors, ["page-two"])
    }

    func testPinnedProfilePostsKeepTheirPinMarker() throws {
        let context = try XCTUnwrap(JSContext())
        context.evaluateScript(#"""
        var captured=[];var document={addEventListener:function(){}};var location={hostname:'x.com',href:'https://x.com/example/all'};
        var window={__contextXProfileHandle:'example',webkit:{messageHandlers:{contextX:{postMessage:s=>captured.push(s)}}},fetch:function(){}};
        function URL(value){this.hostname='x.com';this.pathname=value;}
        function XMLHttpRequest(){};XMLHttpRequest.prototype.open=function(){};XMLHttpRequest.prototype.addEventListener=function(name,callback){this.callback=callback;};
        function tweet(id){return {rest_id:id,core:{user_results:{result:{legacy:{screen_name:'example',name:'Example'}}}},legacy:{full_text:'Post',entities:{media:[{type:'photo',id_str:id,media_url_https:'https://pbs.twimg.com/media/'+id+'.jpg'}]}}};}
        var body={data:{user:{result:{timeline:{timeline:{instructions:[
          {type:'TimelinePinEntry',entry:{entryId:'tweet-100',content:{itemContent:{tweet_results:{result:tweet('100')}}}}},
          {type:'TimelineAddEntries',entries:[{entryId:'tweet-200',content:{itemContent:{tweet_results:{result:tweet('200')}}}}]}
        ]}}}}}};
        """#)
        context.evaluateScript(XWebSession.captureScript)
        context.evaluateScript("var request=new XMLHttpRequest();request.open('GET','/i/api/graphql/current/UserTweetsAndReplies');request.responseText=JSON.stringify(body);request.callback();")
        XCTAssertNil(context.exception)
        let raw = try XCTUnwrap(context.evaluateScript("JSON.stringify(JSON.parse(captured[0]).posts)")?.toString())
        let posts = try JSONDecoder().decode([XWebPost].self, from: Data(raw.utf8))
        XCTAssertEqual(posts.first { $0.id == "100" }?.isPinned, true)
        XCTAssertEqual(posts.first { $0.id == "200" }?.isPinned, false)
        let data = Data(try XCTUnwrap(context.evaluateScript("request.responseText")?.toString()).utf8)
        XCTAssertEqual(try XWebPage.parse(data).posts.sorted { $0.id < $1.id }, posts.sorted { $0.id < $1.id })
    }

    private func makeArchivePayload(id: String, root: URL) throws -> ImportPayload {
        let file = root.appendingPathComponent("\(id).jpg")
        let data = UIGraphicsImageRenderer(size: CGSize(width: 40, height: 40)).jpegData(withCompressionQuality: 0.8) { context in
            UIColor.systemBlue.setFill(); context.fill(CGRect(x: 0, y: 0, width: 40, height: 40))
        }
        try data.write(to: file)
        let source = "https://x.com/example/status/\(id)"
        let document = SocialPostArchiveDocument(version: 1, platform: "X", sourceURL: source, postID: id,
            author: .init(displayName: "Example", handle: "example", profileURL: nil, avatarPath: nil), text: "Archived \(id)", postedAt: nil,
            media: [.init(id: 0, kind: .photo, path: "media/01.jpg", sourceURL: "https://pbs.twimg.com/media/\(id).jpg",
                          contentTypeIdentifier: "public.jpeg", byteCount: Int64(data.count), width: 40, height: 40)])
        return ImportPayload(data: try SocialPostArchiveService.createArchiveDataForTesting(document: document, mediaFiles: [file]),
                             originalName: "example-\(id).contextpost", contentType: .contextSocialPost, kind: .document,
                             sourceURL: source, sourceApplication: "X")
    }
    func testProfileInputAndSearchEscaping() {
        XCTAssertEqual(XWebRoute.handle(" @some_user "), "some_user")
        XCTAssertEqual(XWebRoute.handle("https://twitter.com/some_user/media"), "some_user")
        for input in ["https://evil.example/user", "home", "a/b", "user?x=1", "", "abcdefghijklmnop"] {
            XCTAssertNil(XWebRoute.handle(input), input)
        }
        let query = "cats & dogs #photos from:some_user"
        let components = URLComponents(url: XWebRoute.search(query).url, resolvingAgainstBaseURL: false)
        XCTAssertEqual(components?.queryItems?.first { $0.name == "q" }?.value, query)
        XCTAssertEqual(components?.queryItems?.first { $0.name == "f" }?.value, "media")
    }

    func testCapturedPostsUnblockPaginationBeforePageFinishesLoading() {
        let session = XWebSession()
        session.open(.bookmarks)
        session.webView.stopLoading()
        XCTAssertTrue(session.isLoading)
        session.merge(XMediaBrowser.fixturePosts)
        XCTAssertFalse(session.isLoading)
        session.loadMore()
        XCTAssertTrue(session.isLoadingMore)
    }

    func testTwitterPreviewUsesSharedArchiveMediaWithoutSavingOrDownloadingVideo() async throws {
        let videoURL = URL(string: "https://video.twimg.com/preview.mp4")!
        let post = XWebPost(id: "900", author: "Preview", handle: "preview", text: "A live post", avatar: nil, date: nil,
            media: [.init(kind: "video", url: videoURL, thumbnail: nil, width: 1920, height: 1080)])
        let archive = post.previewArchive()
        XCTAssertEqual(archive.document.platform, "X")
        XCTAssertEqual(archive.document.text, "A live post")
        XCTAssertEqual(archive.media.count, 1)
        let playbackURL = try await archive.media[0].preparedPlaybackURL()
        XCTAssertEqual(playbackURL, videoURL)
        XCTAssertNotNil(archive.remoteResources)
        await archive.remoteResources?.close()
    }

    func testCaptureReadsNestedPostsAndBestVideoWithoutConvertingPostIDsToNumbers() throws {
        let context = try XCTUnwrap(JSContext())
        context.evaluateScript(#"""
        var captured = [];
        var document = {addEventListener:function(){}};
        var location = { hostname:'x.com', href:'https://x.com/home' };
        var window = { webkit:{ messageHandlers:{ contextX:{ postMessage:s => captured.push(s) } } } };
        window.fetch = function() {};
        function URL(value) { this.hostname = 'x.com'; this.pathname = value; }
        function XMLHttpRequest() {}
        XMLHttpRequest.prototype.open = function() {};
        XMLHttpRequest.prototype.addEventListener = function(name, callback) { this.callback = callback; };
        """#)
        context.evaluateScript(XWebSession.captureScript)
        XCTAssertNil(context.exception)
        context.evaluateScript(#"""
        var request = new XMLHttpRequest();
        request.open('GET', '/i/api/graphql/query/Bookmarks');
        request.responseText = JSON.stringify({data:{entries:[{content:{tweet_results:{result:{
          rest_id:'1900000000000000001',
          core:{user_results:{result:{core:{name:'Example',screen_name:'example'},avatar:{image_url:'https://pbs.twimg.com/avatar.jpg'}}}},
          legacy:{full_text:'Hello',created_at:'Wed Oct 14 12:00:00 +0000 2026',extended_entities:{media:[
            {type:'photo',media_url_https:'https://pbs.twimg.com/media/a.jpg',original_info:{width:800,height:600}},
            {type:'video',media_url_https:'https://pbs.twimg.com/poster.jpg',video_info:{variants:[
              {content_type:'application/x-mpegURL',url:'https://video.twimg.com/playlist.m3u8'},
              {content_type:'video/mp4',url:'https://video.twimg.com/low.mp4',bitrate:100},
              {content_type:'video/mp4',url:'https://video.twimg.com/high.mp4',bitrate:900}
            ]}}
          ]}}
        }}}}]}});
        request.callback();
        """#)
        XCTAssertNil(context.exception)
        let raw = try XCTUnwrap(context.evaluateScript("JSON.stringify(JSON.parse(captured[0]).posts)")?.toString())
        let posts = try JSONDecoder().decode([XWebPost].self, from: Data(raw.utf8))
        let post = try XCTUnwrap(posts.first)
        XCTAssertEqual(post.id, "1900000000000000001")
        XCTAssertEqual(post.handle, "example")
        XCTAssertEqual(post.media.map(\.kind), ["photo", "video"])
        XCTAssertEqual(post.media.last?.url.lastPathComponent, "high.mp4")
        XCTAssertTrue(XWebSession.isValid(post))
        XCTAssertEqual(post.metadata.media.count, 2)
        XCTAssertNotNil(post.metadata.postedAt)
        let response = try XCTUnwrap(context.evaluateScript("request.responseText")?.toString())
        let nativePost = try XCTUnwrap(XWebPage.parse(Data(response.utf8)).posts.first)
        XCTAssertEqual(nativePost, post)

        context.evaluateScript(#"""
        var fixture = JSON.parse(request.responseText);
        var tweet = fixture.data.entries[0].content.tweet_results.result;
        var photo = tweet.legacy.extended_entities.media[0];
        delete photo.type;
        tweet.legacy.entities = {media:[photo]};
        tweet.legacy.extended_entities = {media:[]};
        request.responseText = JSON.stringify(fixture);
        request.callback();
        """#)
        let photoRaw = try XCTUnwrap(context.evaluateScript("JSON.stringify(JSON.parse(captured[1]).posts)")?.toString())
        let photoPost = try XCTUnwrap(JSONDecoder().decode([XWebPost].self, from: Data(photoRaw.utf8)).first)
        XCTAssertEqual(photoPost.media.count, 1)
        XCTAssertEqual(photoPost.media.first?.kind, "photo")
        XCTAssertEqual(photoPost.incompleteMedia, false)
        context.evaluateScript(#"""
        var original = JSON.parse(request.responseText).data.entries[0].content.tweet_results.result;
        var repost = JSON.parse(JSON.stringify(original));
        repost.rest_id = '1900000000000000002';
        repost.legacy.retweeted_status_result = {result:original};
        request.responseText = JSON.stringify({data:{instructions:[{entries:[{content:{tweet_results:{result:repost}}}]}]}});
        request.callback();
        """#)
        let repostRaw = try XCTUnwrap(context.evaluateScript("JSON.stringify(JSON.parse(captured[2]).posts)")?.toString())
        let reposts = try JSONDecoder().decode([XWebPost].self, from: Data(repostRaw.utf8))
        XCTAssertEqual(reposts.count, 2)
        XCTAssertTrue(reposts.allSatisfy { $0.isRetweet == true })
        let repostResponse = try XCTUnwrap(context.evaluateScript("request.responseText")?.toString())
        XCTAssertEqual(try XWebPage.parse(Data(repostResponse.utf8)).posts.sorted { $0.id < $1.id }, reposts.sorted { $0.id < $1.id })

    }

    func testGalleryDeduplicatesRetweetsAndImageSizesAndKeepsSelectedSnapshot() throws {
        let original = XMediaBrowser.fixturePosts
        var media = original[0].media[0]
        media = .init(kind: "photo", url: URL(string: media.url.absoluteString + "?name=small")!, thumbnail: nil, width: nil, height: nil, id: "different-id")
        let repeated = XWebPost(id: "444", author: "Repeat", handle: "repeat", text: "", avatar: nil, date: nil, media: [media])
        let items = XGalleryItem.items(from: original + [repeated])
        XCTAssertEqual(items.count, 2)
        XCTAssertEqual(items.map(\.post.id), ["111", "222"])
        let selected = XGallerySelection(initialID: items[1].id, items: items)
        let session = XWebSession()
        session.merge(original)
        session.merge([repeated])
        XCTAssertEqual(selected.items.first { $0.id == selected.initialID }?.post.id, "222")
        XCTAssertEqual(selected.items.count, 2)
    }

    func testBookmarkPaginationScrollsNestedContainerAndWaitsForNextBatch() async throws {
        let session = XWebSession()
        session.webView.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        session.webView.loadHTMLString("""
        <main id="feed" style="height:300px;overflow-y:auto"><div style="height:2400px">Bookmarks</div></main>
        <script>window.scrollCount=0;document.getElementById('feed').addEventListener('scroll',()=>window.scrollCount++);</script>
        """, baseURL: URL(string: "https://x.com/i/bookmarks"))
        var ready = false
        for _ in 0..<40 {
            ready = (try? await session.webView.evaluateJavaScript("!!document.getElementById('feed')")) as? Bool ?? false
            if ready { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTAssertTrue(ready)
        session.merge([XMediaBrowser.fixturePosts[0]])
        session.loadMore()
        XCTAssertTrue(session.isLoadingMore)
        var scrolled = false
        for _ in 0..<40 {
            scrolled = (try? await session.webView.evaluateJavaScript("document.getElementById('feed').scrollTop > 0")) as? Bool ?? false
            if scrolled { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTAssertTrue(scrolled)
        session.merge([XMediaBrowser.fixturePosts[1]])
        for _ in 0..<30 where session.isLoadingMore { try await Task.sleep(for: .milliseconds(100)) }
        XCTAssertFalse(session.isLoadingMore)
        XCTAssertNil(session.paginationMessage)
        XCTAssertEqual(XGalleryItem.items(from: session.posts).count, 2)
    }

    func testBookmarkPaginationReusesPageQueryAndAdvancesReturnedCursor() async throws {
        let session = XWebSession()
        session.webView.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        session.webView.loadHTMLString("<div id='ready'>Ready</div>", baseURL: URL(string: "https://x.com/i/bookmarks"))
        for _ in 0..<40 {
            if (try? await session.webView.evaluateJavaScript("!!document.getElementById('ready')")) as? Bool == true { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        _ = try await session.webView.evaluateJavaScript(#"""
        window.requested = [];
        window.requestOptions = [];
        window.__capture = raw => window.__lastPage = JSON.parse(raw);
        window.fetch = async function(url,options) {
          requested.push(String(url)); requestOptions.push(options);
          const payload = {data:{instructions:[{entries:[
            {content:{cursorType:'Bottom',value:requested.length === 1 ? 'cursor-two' : 'cursor-three'}},
            {content:{nested:{instructions:[{entries:[{content:{cursorType:'Bottom',value:'unrelated-cursor'}}]}]}}}
          ]}]}};
          return {url:String(url),ok:true,status:200,text:async()=>JSON.stringify(payload),json:async()=>payload,clone:()=>({json:async()=>payload})};
        };
        true;
        """#)
        let script = XWebSession.captureScript.replacingOccurrences(
            of: "if (location.hostname !== 'x.com' && location.hostname !== 'www.x.com') return;", with: "")
            .replacingOccurrences(of: "window.webkit.messageHandlers.contextX.postMessage", with: "window.__capture")
        _ = try await session.webView.evaluateJavaScript(script + "; true;")
        let advanced = try await session.webView.callAsyncJavaScript(#"""
        const url = 'https://x.com/i/api/graphql/current/Bookmarks?features=keep-me&variables=' + encodeURIComponent(JSON.stringify({count:20}));
        await window.fetch(url,{method:'GET',headers:{'X-Fixture':'local-test'}});
        await new Promise(resolve => setTimeout(resolve,0));
        return await window.__contextXLoadMore();
        """#, arguments: [:], in: nil, contentWorld: .page) as? Bool
        XCTAssertEqual(advanced, true)
        let cursor = try await session.webView.evaluateJavaScript("JSON.parse(new URL(requested[1]).searchParams.get('variables')).cursor") as? String
        XCTAssertEqual(cursor, "cursor-two")
        let count = try await session.webView.evaluateJavaScript("JSON.parse(new URL(requested[1]).searchParams.get('variables')).count") as? Int
        XCTAssertEqual(count, 20)
        let features = try await session.webView.evaluateJavaScript("new URL(requested[1]).searchParams.get('features')") as? String
        XCTAssertEqual(features, "keep-me")
        let header = try await session.webView.evaluateJavaScript("requestOptions[1].headers['X-Fixture']") as? String
        XCTAssertEqual(header, "local-test")
        let snapshot = try await session.webView.evaluateJavaScript("JSON.stringify(window.__lastPage.nextPage)") as? String
        let capturedPage = try JSONDecoder().decode(XWebPageRequest.self, from: Data(try XCTUnwrap(snapshot).utf8))
        XCTAssertEqual(capturedPage.cursor, "cursor-three")
        XCTAssertEqual(capturedPage.headers["x-fixture"], "local-test")
        XCTAssertNotNil(capturedPage.nextURL)
        let browserResponse = try await session.webView.callAsyncJavaScript(#"""
        return await window.__contextXReadPage({url:requested[0],headers:{'X-Fixture':'old-header'},cursor:'HBa+next/older=='});
        """#, arguments: [:], in: nil, contentWorld: .page) as? [String: Any]
        XCTAssertEqual(browserResponse?["status"] as? Int, 200)
        let browserCursor = try await session.webView.evaluateJavaScript("JSON.parse(new URL(requested[2]).searchParams.get('variables')).cursor") as? String
        XCTAssertEqual(browserCursor, "HBa+next/older==")
        let freshHeader = try await session.webView.evaluateJavaScript("requestOptions[2].headers.get('X-Fixture')") as? String
        XCTAssertEqual(freshHeader, "local-test")
        let cache = try await session.webView.evaluateJavaScript("requestOptions[2].cache") as? String
        XCTAssertEqual(cache, "no-store")
        let credentials = try await session.webView.evaluateJavaScript("requestOptions[2].credentials") as? String
        XCTAssertEqual(credentials, "include")
    }

    func testProfilePhotoDOMFallbackPreservesAuthorAndPost() async throws {
        let session = XWebSession()
        session.webView.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        session.webView.loadHTMLString("""
        <a href="/photographer/status/900/photo/1"><img id="photo" src="https://pbs.twimg.com/media/profile-photo.jpg?name=small"></a>
        """, baseURL: URL(string: "https://x.com/photographer/media"))
        for _ in 0..<40 {
            if (try? await session.webView.evaluateJavaScript("!!document.getElementById('photo')")) as? Bool == true { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        _ = try await session.webView.evaluateJavaScript("window.__capture = raw => window.__photos = JSON.parse(raw); true;")
        let script = XWebSession.captureScript
            .replacingOccurrences(of: "if (location.hostname !== 'x.com' && location.hostname !== 'www.x.com') return;", with: "")
            .replacingOccurrences(of: "window.webkit.messageHandlers.contextX.postMessage", with: "window.__capture")
        _ = try await session.webView.evaluateJavaScript(script + "; document.dispatchEvent(new Event('DOMContentLoaded')); true;")
        var raw: String?
        for _ in 0..<30 {
            raw = (try? await session.webView.evaluateJavaScript("window.__photos ? JSON.stringify(window.__photos.posts) : ''")) as? String
            if let raw, !raw.isEmpty { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        let data = Data(try XCTUnwrap(raw).utf8)
        let post = try XCTUnwrap(JSONDecoder().decode([XWebPost].self, from: data).first)
        XCTAssertEqual(post.id, "900")
        XCTAssertEqual(post.handle, "photographer")
        XCTAssertEqual(post.media.first?.kind, "photo")
        XCTAssertTrue(post.media.first?.url.absoluteString.contains("name=large") == true)
        XCTAssertTrue(XWebSession.isValid(post))
        _ = try await session.webView.evaluateJavaScript("window.__contextXProfileHandle='photographer';document.querySelector('a').href='/i/status/901/photo/1';document.dispatchEvent(new Event('DOMContentLoaded'));true;")
        var gridPost: XWebPost?
        for _ in 0..<30 {
            let snapshot = (try? await session.webView.evaluateJavaScript("window.__photos ? JSON.stringify(window.__photos.posts) : ''")) as? String ?? ""
            gridPost = try? JSONDecoder().decode([XWebPost].self, from: Data(snapshot.utf8)).first
            if gridPost?.id == "901" { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTAssertEqual(gridPost?.id, "901")
        XCTAssertEqual(gridPost?.handle, "photographer")
        XCTAssertEqual(gridPost?.media.first?.kind, "photo")
    }

    func testRejectsUntrustedMediaAndMalformedIdentity() throws {
        func post(_ id: String = "123", url: String = "https://pbs.twimg.com/media/a.jpg") -> XWebPost {
            XWebPost(id: id, author: "Example", handle: "example", text: "", avatar: nil, date: nil,
                     media: [.init(kind: "photo", url: URL(string: url)!, thumbnail: nil, width: nil, height: nil)])
        }
        XCTAssertTrue(XWebSession.isValid(post()))
        XCTAssertFalse(XWebSession.isValid(post("../x")))
        XCTAssertFalse(XWebSession.isValid(post(url: "https://pbs.twimg.com.evil.example/a.jpg")))
        XCTAssertFalse(XWebSession.isValid(post(url: "http://pbs.twimg.com/a.jpg")))
        XCTAssertFalse(XWebSession.isValid(post(url: "file:///private/a.jpg")))
    }
}

private actor XPageTestServer {
    var cursors: [String] = []
    let failFirst: Bool
    let failureStatus: Int
    init(failFirst: Bool = false, failureStatus: Int = 503) {
        self.failFirst = failFirst
        self.failureStatus = failureStatus
    }

    func load(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let url = try XCTUnwrap(request.url)
        let raw = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "variables" }?.value)
        let variables = try JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any]
        let cursor = variables?["cursor"] as? String ?? ""
        cursors.append(cursor)
        try await Task.sleep(for: .milliseconds(250))
        let status = failFirst && cursors.count == 1 ? failureStatus : 200
        let id = cursor == "page-two" ? "222" : "333"
        let next = cursor == "page-two" ? "page-three" : "page-four"
        let body = """
        {"data":{"bookmark_timeline_v2":{"timeline":{"instructions":[{"entries":[
        {"content":{"itemContent":{"tweet_results":{"result":{"rest_id":"\(id)",
        "core":{"user_results":{"result":{"legacy":{"screen_name":"example","name":"Example"}}}},
        "legacy":{"full_text":"Next page","extended_entities":{"media":[{"type":"photo","id_str":"\(id)","media_url_https":"https://pbs.twimg.com/media/\(id).jpg"}]}}}}}}},
        {"content":{"cursorType":"Bottom","value":"\(next)"}}
        ]}]}}}}
        """
        return (Data(body.utf8), HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!)
    }
}

private actor XSparseBookmarkServer {
    var cursors: [String] = []
    let retweetFirstMedia: Bool

    init(retweetFirstMedia: Bool = false) { self.retweetFirstMedia = retweetFirstMedia }

    func load(_ request: URLRequest) throws -> (Data, HTTPURLResponse) {
        let url = try XCTUnwrap(request.url)
        let raw = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "variables" }?.value)
        let variables = try JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any]
        let cursor = try XCTUnwrap(variables?["cursor"] as? String)
        cursors.append(cursor)
        let index = try XCTUnwrap(Int(cursor))
        let media: [[String: Any]] = index >= 6 ? [["type": "photo", "id_str": String(700 + index), "media_url_https": "https://pbs.twimg.com/media/bookmark-\(700 + index).jpg"]] : []
        var tweet: [String: Any] = ["rest_id": String(700 + index),
            "core": ["user_results": ["result": ["legacy": ["screen_name": "example", "name": "Example"]]]],
            "legacy": ["full_text": "Bookmark", "extended_entities": ["media": media]]]
        if retweetFirstMedia && index == 6 {
            let original = tweet
            var legacy = try XCTUnwrap(tweet["legacy"] as? [String: Any])
            legacy["retweeted_status_result"] = ["result": original]
            tweet["legacy"] = legacy
            tweet["rest_id"] = "1706"
        }
        var entries: [[String: Any]] = [["content": ["itemContent": ["tweet_results": ["result": tweet]]]]]
        if index < 40 { entries.append(["content": ["cursorType": "Bottom", "value": String(index + 1)]]) }
        let body = try JSONSerialization.data(withJSONObject: ["data": ["timeline": ["instructions": [["entries": entries]]]]])
        return (body, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
    }
}

private actor XRepeatedBookmarkServer {
    var cursors: [String] = []

    func body(cursor: String, id: String) throws -> Data {
        let tweet: [String: Any] = ["rest_id": id,
            "core": ["user_results": ["result": ["legacy": ["screen_name": "example", "name": "Example"]]]],
            "legacy": ["full_text": "Bookmark", "extended_entities": ["media": [["type": "photo", "media_url_https": "https://pbs.twimg.com/media/initial-\(id).jpg"]]]]]
        return try JSONSerialization.data(withJSONObject: ["data": ["bookmark_timeline_v2": ["timeline": ["instructions": [["entries": [
            ["content": ["tweet_results": ["result": tweet]]], ["content": ["cursorType": "Bottom", "value": cursor]]
        ]]]]]]])
    }

    func load(_ request: URLRequest) throws -> (Data, HTTPURLResponse) {
        let url = try XCTUnwrap(request.url)
        let raw = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "variables" }?.value)
        let variables = try JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any]
        let cursor = try XCTUnwrap(variables?["cursor"] as? String)
        cursors.append(cursor)
        let data = try body(cursor: cursor == "stalled" ? "stalled" : "next-after", id: cursor == "stalled" ? "1" : "107")
        return (data, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
    }
}
