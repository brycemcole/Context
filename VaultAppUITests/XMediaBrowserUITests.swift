import XCTest

final class XMediaBrowserUITests: XCTestCase {
    @MainActor
    func testRelatedMediaSurvivesClosingAndReopeningPost() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-ui-testing-content", "-twitter.openAsPost", "YES"]
        app.launchEnvironment["UI_TEST_X_GALLERY"] = "1"
        app.launch()
        let folder = app.buttons["folder.twitter"]
        XCTAssertTrue(folder.waitForExistence(timeout: 8))
        folder.tap()
        for attempt in 0..<2 {
            let first = app.buttons["Media by @first_author"]
            XCTAssertTrue(first.waitForExistence(timeout: 5))
            first.tap()
            let related = app.buttons["twitter.related.222"]
            for _ in 0..<6 { if related.isHittable { break }; app.swipeUp() }
            XCTAssertTrue(related.isHittable)
            XCTAssertFalse(app.buttons["twitter.related.111"].exists)
            if attempt == 0 {
                app.navigationBars["Post"].buttons.element(boundBy: 0).tap()
            } else {
                let attachment = XCTAttachment(screenshot: app.screenshot())
                attachment.name = "Related media after reopening post"
                attachment.lifetime = .keepAlways
                add(attachment)
            }
        }
    }

    @MainActor
    func testProfileSwitchesBetweenPhotosAndVideosTabs() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-ui-testing-content", "-twitter.openAsPost", "YES"]
        app.launchEnvironment["UI_TEST_X_GALLERY"] = "1"
        app.launchEnvironment["UI_TEST_X_PROFILE_MIXED"] = "1"
        app.launch()
        let folder = app.buttons["folder.twitter"]
        XCTAssertTrue(folder.waitForExistence(timeout: 8)); folder.tap()
        let first = app.buttons["Media by @first_author"]
        XCTAssertTrue(first.waitForExistence(timeout: 5)); first.tap()
        app.buttons["social.xAuthor"].tap()
        XCTAssertTrue(app.navigationBars["@first_author"].waitForExistence(timeout: 5))
        let photo = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "twitter.media.7001.")).firstMatch
        let video = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "twitter.media.7002.")).firstMatch
        let mediaPicker = app.segmentedControls["twitter.profileMedia"]
        XCTAssertTrue(mediaPicker.waitForExistence(timeout: 5))
        mediaPicker.buttons["Photos"].tap()
        XCTAssertTrue(photo.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertFalse(video.exists)
        XCTAssertTrue(app.buttons["twitter.searchOlder"].exists)
        mediaPicker.buttons["Videos"].tap()
        XCTAssertTrue(video.waitForExistence(timeout: 5))
        let attachment = XCTAttachment(screenshot: app.screenshot()); attachment.name = "Profile Videos tab"; attachment.lifetime = .keepAlways; add(attachment)
        mediaPicker.buttons["Photos"].tap()
        XCTAssertTrue(photo.waitForExistence(timeout: 5))
        photo.tap()
        XCTAssertTrue(app.buttons["social.xAuthor"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["social.xAuthor"].label.contains("@first_author"))
    }

    @MainActor
    func testRelatedMediaUnderPostOpensSharedViewerAndArchivesInPlace() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-ui-testing-content", "-twitter.openAsPost", "YES"]
        app.launchEnvironment["UI_TEST_X_GALLERY"] = "1"
        app.launch()
        let folder = app.buttons["folder.twitter"]
        XCTAssertTrue(folder.waitForExistence(timeout: 8)); folder.tap()
        let first = app.buttons["Media by @first_author"]
        XCTAssertTrue(first.waitForExistence(timeout: 5)); first.tap()
        let related = app.buttons["twitter.related.222"]
        for _ in 0..<6 { if related.isHittable { break }; app.swipeUp() }
        XCTAssertTrue(related.waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["twitter.related.111"].exists)
        let attachment = XCTAttachment(screenshot: app.screenshot()); attachment.name = "Related media beneath Twitter post"; attachment.lifetime = .keepAlways; add(attachment)
        related.tap()
        XCTAssertTrue(app.buttons["social.xAuthor"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["social.xAuthor"].label.contains("@second_author"), app.debugDescription)
        let archive = app.buttons["twitter.archive"]
        archive.tap()
        expectation(for: NSPredicate(format: "label == 'Archived'"), evaluatedWith: archive)
        waitForExpectations(timeout: 15)
        XCTAssertTrue(app.navigationBars["Post"].exists)
        app.buttons["social.xAuthor"].tap()
        XCTAssertTrue(app.navigationBars["@second_author"].waitForExistence(timeout: 5))
    }

    @MainActor
    func testSwipeUpFromFullscreenRevealsRelatedMediaBelowPost() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-ui-testing-content", "-twitter.openAsPost", "NO"]
        app.launchEnvironment["UI_TEST_X_GALLERY"] = "1"
        app.launch()
        let folder = app.buttons["folder.twitter"]
        XCTAssertTrue(folder.waitForExistence(timeout: 8)); folder.tap()
        let first = app.buttons["Media by @first_author"]
        XCTAssertTrue(first.waitForExistence(timeout: 5)); first.tap()
        XCTAssertTrue(app.buttons["Close Viewer"].waitForExistence(timeout: 5))
        let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.65))
        let end = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.25))
        start.press(forDuration: 0.05, thenDragTo: end)
        let related = app.buttons["twitter.related.222"]
        XCTAssertTrue(related.waitForExistence(timeout: 6))
        XCTAssertTrue(related.isHittable)
        XCTAssertFalse(app.buttons["Close Viewer"].exists)
    }

    @MainActor
    func testHideRetweetsFiltersImmediatelyAndPersistsAfterRelaunch() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-ui-testing-content"]
        app.launchEnvironment["UI_TEST_X_GALLERY"] = "1"
        app.launchEnvironment["UI_TEST_X_RETWEET_FILTER"] = "1"
        app.launch()
        let folder = app.buttons["folder.twitter"]
        XCTAssertTrue(folder.waitForExistence(timeout: 8))
        folder.tap()
        let repost = app.buttons["Media by @reposter"]
        let original = app.buttons["Media by @first_author"]
        XCTAssertTrue(original.waitForExistence(timeout: 5))
        if !repost.exists {
            app.buttons["X media options"].tap()
            app.buttons["twitter.hideRetweets"].tap()
            XCTAssertTrue(repost.waitForExistence(timeout: 3))
        }
        app.buttons["X media options"].tap()
        app.buttons["twitter.hideRetweets"].tap()
        XCTAssertFalse(repost.exists)
        XCTAssertTrue(original.exists)
        app.terminate()
        app.launch()
        XCTAssertTrue(folder.waitForExistence(timeout: 8))
        folder.tap()
        XCTAssertTrue(original.waitForExistence(timeout: 5))
        XCTAssertFalse(repost.exists)
        app.buttons["X media options"].tap()
        app.buttons["twitter.hideRetweets"].tap()
        XCTAssertTrue(repost.waitForExistence(timeout: 3))
    }

    @MainActor
    func testArchiveThenScrollLoadsNextPageWithoutReturningToWeb() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-ui-testing-content", "-storage.gridColumnCount", "4"]
        app.launchEnvironment["UI_TEST_X_GALLERY"] = "1"
        app.launchEnvironment["UI_TEST_X_GALLERY_LARGE"] = "1"
        app.launchEnvironment["UI_TEST_X_PAGINATION"] = "1"
        app.launch()
        let folder = app.buttons["folder.twitter"]
        XCTAssertTrue(folder.waitForExistence(timeout: 8))
        folder.tap()
        let first = app.buttons["Media by @first_author"]
        XCTAssertTrue(first.waitForExistence(timeout: 5))
        first.tap()
        let archive = app.buttons["twitter.archive"]
        XCTAssertTrue(archive.waitForExistence(timeout: 5))
        archive.tap()
        expectation(for: NSPredicate(format: "label == 'Archived'"), evaluatedWith: archive)
        waitForExpectations(timeout: 15)
        app.navigationBars["Post"].buttons.element(boundBy: 0).tap()
        let nextPage = app.buttons["Media by @next_page"]
        for _ in 0..<16 {
            if nextPage.exists { break }
            app.swipeUp()
        }
        XCTAssertTrue(nextPage.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertTrue(app.navigationBars["Twitter"].exists)
        XCTAssertFalse(app.webViews.firstMatch.isHittable)
    }

    @MainActor
    func testArchiveThenRepeatedBookmarkPageRecoversWithoutLeavingGallery() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-ui-testing-content", "-storage.gridColumnCount", "4"]
        app.launchEnvironment["UI_TEST_X_GALLERY"] = "1"
        app.launchEnvironment["UI_TEST_X_GALLERY_LARGE"] = "1"
        app.launchEnvironment["UI_TEST_X_PAGINATION"] = "1"
        app.launchEnvironment["UI_TEST_X_REPEATED_PAGE"] = "1"
        app.launch()
        let folder = app.buttons["folder.twitter"]
        XCTAssertTrue(folder.waitForExistence(timeout: 8))
        folder.tap()
        let first = app.buttons["Media by @first_author"]
        XCTAssertTrue(first.waitForExistence(timeout: 5))
        first.tap()
        let archive = app.buttons["twitter.archive"]
        XCTAssertTrue(archive.waitForExistence(timeout: 5))
        archive.tap()
        expectation(for: NSPredicate(format: "label == 'Archived'"), evaluatedWith: archive)
        waitForExpectations(timeout: 15)
        app.navigationBars["Post"].buttons.element(boundBy: 0).tap()
        let nextPage = app.buttons["Media by @next_page"]
        for _ in 0..<16 {
            if nextPage.exists { break }
            app.swipeUp()
        }
        XCTAssertTrue(nextPage.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertTrue(app.navigationBars["Twitter"].exists)
        XCTAssertFalse(app.webViews.firstMatch.isHittable)
    }

    @MainActor
    func testBrowsingRemainsInteractiveWhileTwoPostsArchive() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-ui-testing-content"]
        app.launchEnvironment["UI_TEST_X_GALLERY"] = "1"
        app.launchEnvironment["UI_TEST_X_ARCHIVE_DELAY"] = "1"
        app.launch()
        let folder = app.buttons["folder.twitter"]
        XCTAssertTrue(folder.waitForExistence(timeout: 8))
        folder.tap()
        for handle in ["first_author", "second_author"] {
            let post = app.buttons["Media by @\(handle)"]
            XCTAssertTrue(post.waitForExistence(timeout: 5))
            post.tap()
            let archive = app.buttons["twitter.archive"]
            XCTAssertTrue(archive.waitForExistence(timeout: 5))
            archive.tap()
            XCTAssertEqual(archive.label, "Saving…")
            app.navigationBars["Post"].buttons.element(boundBy: 0).tap()
        }
        let profile = app.buttons["twitter.source.Profile"]
        XCTAssertTrue(profile.isHittable)
        profile.tap()
        let query = app.textFields["x.query"]
        XCTAssertTrue(query.waitForExistence(timeout: 5))
        query.tap()
        query.typeText("still_browsing")
        XCTAssertEqual(query.value as? String, "still_browsing")
    }

    @MainActor
    func testProfileHeaderScrollsWithGalleryWithoutDuplicatedUsername() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-ui-testing-content", "-storage.gridColumnCount", "2"]
        app.launchEnvironment["UI_TEST_X_GALLERY"] = "1"
        app.launchEnvironment["UI_TEST_X_GALLERY_LARGE"] = "1"
        app.launch()
        let folder = app.buttons["folder.twitter"]
        XCTAssertTrue(folder.waitForExistence(timeout: 8))
        folder.tap()
        let first = app.buttons["Media by @first_author"]
        XCTAssertTrue(first.waitForExistence(timeout: 5))
        first.tap()
        app.buttons["social.xAuthor"].tap()
        XCTAssertTrue(app.navigationBars["@first_author"].waitForExistence(timeout: 5))
        let top = XCTAttachment(screenshot: app.screenshot())
        top.name = "Twitter profile header at top"; top.lifetime = .keepAlways; add(top)
        let source = app.buttons["twitter.source.Profile"]
        XCTAssertTrue(source.isHittable)
        let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.83))
        let end = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.3))
        start.press(forDuration: 0.05, thenDragTo: end)
        start.press(forDuration: 0.05, thenDragTo: end)
        let scrolled = XCTAttachment(screenshot: app.screenshot())
        scrolled.name = "Twitter profile header scrolled"; scrolled.lifetime = .keepAlways; add(scrolled)
        XCTAssertFalse(source.isHittable, "Profile pills should scroll away with the gallery")
        XCTAssertFalse(app.textFields["x.query"].exists, "Viewing a profile should not repeat its username in an editor")
        XCTAssertTrue(app.navigationBars["@first_author"].exists)
    }

    @MainActor
    func testGalleryCardBottomEdgeDoesNotOpenNextRow() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-ui-testing-content", "-storage.gridColumnCount", "2"]
        app.launchEnvironment["UI_TEST_X_GALLERY"] = "1"
        app.launchEnvironment["UI_TEST_X_GALLERY_LARGE"] = "1"
        app.launch()
        let folder = app.buttons["folder.twitter"]
        XCTAssertTrue(folder.waitForExistence(timeout: 8))
        folder.tap()
        let first = app.buttons["Media by @first_author"]
        XCTAssertTrue(first.waitForExistence(timeout: 5))
        first.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.92)).tap()
        XCTAssertTrue(app.buttons["social.xAuthor"].waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(app.buttons["social.xAuthor"].label.contains("@first_author"), app.debugDescription)
    }

    @MainActor
    func testArchivedXAuthorOpensProfileGallery() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-ui-testing-content"]
        app.launchEnvironment["UI_TEST_SOCIAL_POST"] = "1"
        app.launchEnvironment["UI_TEST_SOCIAL_PLATFORM"] = "X"
        app.launch()
        XCTAssertTrue(app.navigationBars["context"].waitForExistence(timeout: 10))
        let barSearch = app.navigationBars["context"].buttons["Search"]
        if barSearch.exists { barSearch.tap() } else { app.searchFields.firstMatch.tap() }
        let search = app.searchFields.firstMatch
        XCTAssertTrue(search.waitForExistence(timeout: 5))
        search.typeText("Social")
        let post = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Social Fixture'")).firstMatch
        XCTAssertTrue(post.waitForExistence(timeout: 8))
        post.tap()
        let author = app.buttons["social.xAuthor"]
        XCTAssertTrue(author.waitForExistence(timeout: 10), app.debugDescription)
        author.tap()
        XCTAssertTrue(app.navigationBars["@socialfixture"].waitForExistence(timeout: 8))
        XCTAssertFalse(app.navigationBars.buttons["Done"].exists)
        XCTAssertFalse(app.textFields["x.query"].exists)
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "Archived X author opens profile"
        screenshot.lifetime = .keepAlways
        add(screenshot)
    }

    @MainActor
    func testSettingsOpensXLoginAndNativeGalleryControls() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-ui-testing-content"]
        app.launch()
        XCTAssertTrue(app.navigationBars["context"].waitForExistence(timeout: 10))
        app.buttons["Storage options"].tap()
        let settings = app.buttons["Settings & Storage Health"]
        for _ in 0..<6 where !settings.isHittable { app.swipeUp() }
        settings.tap()
        let login = app.buttons["X / Twitter Login & Media"]
        for _ in 0..<9 where !login.isHittable { app.swipeUp() }
        XCTAssertTrue(login.waitForExistence(timeout: 5))
        login.tap()
        XCTAssertTrue(app.navigationBars["Twitter"].waitForExistence(timeout: 8))
        XCTAssertTrue(app.webViews.firstMatch.waitForExistence(timeout: 15))
        let signIn = app.webViews.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS[c] 'Sign in'")).firstMatch
        XCTAssertTrue(signIn.waitForExistence(timeout: 35), app.debugDescription)
        let web = XCTAttachment(screenshot: app.screenshot())
        web.name = "X embedded login"
        web.lifetime = .keepAlways
        add(web)
        app.buttons["Show Gallery"].tap()
        XCTAssertTrue(app.buttons["Load More Media"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["X media options"].exists)
        let gallery = XCTAttachment(screenshot: app.screenshot())
        gallery.name = "X gallery signed out"
        gallery.lifetime = .keepAlways
        add(gallery)
    }

    @MainActor
    func testDirectMediaViewerStartsAtTappedItem() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-ui-testing-content", "-twitter.openAsPost", "NO"]
        app.launchEnvironment["UI_TEST_X_GALLERY"] = "1"
        app.launch()
        let folder = app.buttons["folder.twitter"]
        XCTAssertTrue(folder.waitForExistence(timeout: 8))
        folder.tap()
        let second = app.buttons["Media by @second_author"]
        XCTAssertTrue(second.waitForExistence(timeout: 5))
        second.tap()
        let close = app.buttons["Close Viewer"]
        XCTAssertTrue(close.waitForExistence(timeout: 8))
        close.tap()
        XCTAssertTrue(app.buttons["social.xAuthor"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["social.xAuthor"].label.contains("@second_author"))
        XCTAssertTrue(app.buttons["Archived image"].exists)
    }

    @MainActor
    func testTwitterFolderOpensCorrectPostAndArchivesWithoutLeaving() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-ui-testing-content"]
        app.launchEnvironment["UI_TEST_X_GALLERY"] = "1"
        app.launch()
        let folder = app.buttons["folder.twitter"]
        XCTAssertTrue(folder.waitForExistence(timeout: 8))
        folder.tap()
        XCTAssertTrue(app.navigationBars["Twitter"].waitForExistence(timeout: 5))
        let first = app.buttons["Media by @first_author"]
        let second = app.buttons["Media by @second_author"]
        XCTAssertTrue(second.waitForExistence(timeout: 5))
        XCTAssertTrue(first.exists)
        XCTAssertFalse(app.buttons["Media by @retweet"].exists)
        second.tap()
        XCTAssertTrue(app.buttons["social.xAuthor"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["social.xAuthor"].label.contains("@second_author"))
        XCTAssertFalse(app.buttons["social.xAuthor"].label.contains("@first_author"))
        XCTAssertTrue(app.buttons["social.xAuthor"].exists)
        let archive = app.buttons["twitter.archive"]
        archive.tap()
        let saved = NSPredicate(format: "label == 'Archived'")
        expectation(for: saved, evaluatedWith: archive)
        waitForExpectations(timeout: 15)
        XCTAssertTrue(app.navigationBars["Post"].exists)
        XCTAssertTrue(app.buttons["social.xAuthor"].label.contains("@second_author"))
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "Twitter post stays open after archiving"
        screenshot.lifetime = .keepAlways
        add(screenshot)
        app.buttons["social.xAuthor"].tap()
        XCTAssertTrue(app.navigationBars["@second_author"].waitForExistence(timeout: 5))
    }
}
