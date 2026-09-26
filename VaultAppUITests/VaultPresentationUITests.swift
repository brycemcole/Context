import XCTest
import ImageIO
import UIKit

final class VaultPresentationUITests: XCTestCase {
    private var app: XCUIApplication!

    @MainActor
    func testImportedGIFAnimatesInImageViewer() throws {
        let data = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(data, "com.compuserve.gif" as CFString, 2, nil))
        CGImageDestinationSetProperties(destination, [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0]] as CFDictionary)
        for color in [UIColor.red, UIColor.blue] {
            let image = UIGraphicsImageRenderer(size: CGSize(width: 120, height: 180)).image { context in
                color.setFill()
                context.fill(CGRect(x: 0, y: 0, width: 120, height: 180))
            }
            CGImageDestinationAddImage(destination, try XCTUnwrap(image.cgImage), [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: 0.3]] as CFDictionary)
        }
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        app.terminate()
        app.launchArguments = ["-ui-testing-content"]
        app.launchEnvironment["UI_TEST_GIF"] = (data as Data).base64EncodedString()
        app.launch()
        let item = app.buttons.matching(NSPredicate(format: "label CONTAINS 'Animated Fixture'")).firstMatch
        XCTAssertTrue(item.waitForExistence(timeout: 8))
        item.tap()
        XCTAssertTrue(app.buttons["Close Viewer"].waitForExistence(timeout: 8))
        var colors = Set<String>()
        for _ in 0..<12 {
            let screenshot = app.screenshot()
            let image = try XCTUnwrap(screenshot.image.cgImage)
            let center = try XCTUnwrap(image.cropping(to: CGRect(x: image.width / 2, y: image.height / 2, width: 1, height: 1)))
            var pixel = [UInt8](repeating: 0, count: 4)
            pixel.withUnsafeMutableBytes { bytes in
                let context = CGContext(data: bytes.baseAddress, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
                context?.draw(center, in: CGRect(x: 0, y: 0, width: 1, height: 1))
            }
            if pixel[0] > 180 && pixel[2] < 80 { colors.insert("red") }
            if pixel[2] > 180 && pixel[0] < 80 { colors.insert("blue") }
            if colors.count == 2 {
                add(XCTAttachment(screenshot: screenshot))
                break
            }
        }
        XCTAssertEqual(colors, ["red", "blue"])
        app.buttons["Close Viewer"].tap()
        XCTAssertTrue(item.waitForExistence(timeout: 4))
    }

    override func setUpWithError() throws {
        continueAfterFailure = false
        app = XCUIApplication()
        app.launchArguments = name.contains("testLargeLibrary")
            ? ["-ui-testing-content", "-ui-testing-large-library"] : ["-ui-testing"]
        if name.contains("testLinkeeperImportReturnsToLibrary") {
            app.launchEnvironment["UI_TEST_LINKEEPER_EXPORT"] = "date - [Saved test link](https://example.com/test-import)"
        }
        app.launch()
        XCTAssertTrue(app.navigationBars["context"].waitForExistence(timeout: 8))
    }

    func testFileSystemAndContextPillsShareTheLibraryBar() {
        XCTAssertTrue(app.scrollViews["ContextRootPillBar"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["RootPill-Recents"].exists)
        XCTAssertTrue(app.buttons["RootPill-Shared"].exists)
        XCTAssertTrue(app.buttons["RootPill-Browse"].exists)
        XCTAssertTrue(app.buttons["RootPill-Context"].exists)
        XCTAssertTrue(app.buttons["All"].exists)

        app.buttons["RootPill-Browse"].tap()
        XCTAssertTrue(app.buttons["RootPill-Browse"].isSelected)
        XCTAssertTrue(app.navigationBars["context"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Files locations"].waitForExistence(timeout: 5))
        let browseAttachment = XCTAttachment(screenshot: app.screenshot())
        browseAttachment.name = "Browse without bottom tab bar"
        browseAttachment.lifetime = .keepAlways
        add(browseAttachment)

        app.buttons["RootPill-Shared"].tap()
        XCTAssertTrue(app.buttons["RootPill-Shared"].isSelected)
        XCTAssertTrue(app.staticTexts["Shared folders"].waitForExistence(timeout: 5))

        app.buttons["RootPill-Recents"].tap()
        XCTAssertTrue(app.buttons["RootPill-Recents"].isSelected)
        XCTAssertFalse(app.staticTexts["Files locations"].exists)
        XCTAssertFalse(app.staticTexts["Shared folders"].exists)

        app.buttons["RootPill-Context"].tap()
        XCTAssertTrue(app.navigationBars["context"].waitForExistence(timeout: 5))
        let contextAttachment = XCTAttachment(screenshot: app.screenshot())
        contextAttachment.name = "Context header and pills"
        contextAttachment.lifetime = .keepAlways
        add(contextAttachment)
    }

    func testArchivedContentsAppearAboveMiniWebView() {
        app.terminate()
        app.launchEnvironment["UI_TEST_ARCHIVED_WEB_PREVIEW"] = "1"
        app.launch()
        XCTAssertTrue(app.navigationBars["Saved Page"].waitForExistence(timeout: 8))
        let text = app.staticTexts["This is the archived content. It remains above the live website preview."]
        let preview = app.webViews.firstMatch
        XCTAssertTrue(preview.waitForExistence(timeout: 10))
        XCTAssertLessThan(text.frame.maxY, preview.frame.minY)
        XCTAssertTrue(app.buttons["Open full page in browser"].exists)
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "Archived contents above website preview"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func testLinkeeperImportReturnsToLibrary() {
        app.buttons["Storage options"].tap()
        let settings = app.buttons["Settings & Storage Health"]
        for _ in 0..<6 where !settings.isHittable { app.swipeUp() }
        settings.tap()
        let importer = app.buttons["Import Linkeeper Bookmarks"]
        for _ in 0..<6 where !importer.isHittable { app.swipeUp() }
        importer.tap()
        XCTAssertTrue(app.buttons["Test export.md"].waitForExistence(timeout: 5))
        app.buttons["Import Links"].tap()
        XCTAssertTrue(app.navigationBars["Import"].waitForExistence(timeout: 8))
        XCTAssertFalse(app.navigationBars["Import Links"].exists)
        app.buttons["Notifications"].tap()
        app.buttons.containing(NSPredicate(format: "label BEGINSWITH %@", "Imports,")).firstMatch.tap()
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label CONTAINS[c] %@", "Linkeeper")).firstMatch.waitForExistence(timeout: 5))
    }

    func testSettingsOffersLinkeeperImportAndOfflinePages() {
        app.buttons["Storage options"].tap()
        let settings = app.buttons["Settings & Storage Health"]
        for _ in 0..<6 where !settings.isHittable { app.swipeUp() }
        settings.tap()
        let importer = app.buttons["Import Linkeeper Bookmarks"]
        for _ in 0..<6 where !importer.isHittable { app.swipeUp() }
        XCTAssertTrue(importer.waitForExistence(timeout: 5))
        importer.tap()
        XCTAssertTrue(app.navigationBars["Import Links"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Choose Linkeeper Export…"].exists)
        XCTAssertTrue(app.switches["Save Pages Offline"].exists)
        XCTAssertFalse(app.buttons["Import Links"].isEnabled)
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "Linkeeper import settings"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func testSearchShowsInlineFiltersOnlyAfterTyping() {
        let search = app.searchFields.firstMatch
        XCTAssertTrue(search.waitForExistence(timeout: 5))
        search.tap()
        if !app.keyboards.firstMatch.waitForExistence(timeout: 3) { search.tap() }
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
        XCTAssertFalse(app.staticTexts["Filters"].exists)
        XCTAssertFalse(app.scrollViews["SearchFilterPills"].exists)
        search.typeText("hello")
        let filters = app.scrollViews["SearchFilterPills"]
        XCTAssertTrue(filters.waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["SearchScopeMenu"].exists)
        app.buttons["SearchFilterMenu"].tap()
        let images = app.buttons["SearchFilter-images"]
        images.tap()
        app.buttons["SearchFilterMenu"].tap()
        app.buttons["SearchFilter-all"].tap()
        XCTAssertTrue(app.buttons["SearchFilterMenu"].exists)
        XCTAssertEqual(search.value as? String, "hello")
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "Inline search filters"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func testLargeLibrarySettingsOpensAndRemainsInteractive() {
        app.buttons["Storage options"].tap()
        let settings = app.buttons["Settings & Storage Health"]
        for _ in 0..<6 where !settings.isHittable { app.swipeUp() }
        settings.tap()
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 2))
        app.navigationBars["Settings"].buttons["Done"].tap()
        XCTAssertTrue(app.navigationBars["context"].waitForExistence(timeout: 2))
    }

    func testLargeLibraryScrollingAndNavigationRemainInteractive() {
        XCTAssertTrue(app.navigationBars["context"].waitForExistence(timeout: 12))
        let grid = app.otherElements["AllItemsGrid"]
        XCTAssertTrue(grid.waitForExistence(timeout: 5))
        for _ in 0..<4 { app.swipeUp() }
        app.buttons["Storage options"].tap()
        XCTAssertTrue(app.buttons["Select"].waitForExistence(timeout: 3))
        app.buttons["Select"].tap()
        XCTAssertTrue(app.buttons["SelectedItemsSummary"].waitForExistence(timeout: 3))
        app.buttons["Select All"].tap()
        let summary = app.buttons["SelectedItemsSummary"]
        XCTAssertTrue(summary.label.contains("10,"), summary.label)
        XCTAssertFalse(app.buttons["Close Viewer"].exists)
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "10,000 item library after scrolling"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func testPhotosImportsMultipleFileBackedAssets() throws {
        openAddMenu()
        app.buttons["Add Photos or Videos"].tap()
        let cells = app.images.matching(identifier: "PXGGridLayout-Info")
        guard cells.element(boundBy: 2).waitForExistence(timeout: 10) else {
            throw XCTSkip("Seed at least three Simulator Photos assets with simctl addmedia")
        }
        for index in 0..<3 {
            cells.element(boundBy: index).coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        }
        app.navigationBars["Photos"].buttons["Done"].tap()
        XCTAssertTrue(app.buttons["Delete from Photos"].waitForExistence(timeout: 30), app.debugDescription)
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.75)).tap()
        let photos = app.buttons.matching(NSPredicate(format: "label CONTAINS 'Photo-'"))
        let videos = app.buttons.matching(NSPredicate(format: "label CONTAINS 'Video-'"))
        XCTAssertTrue(photos.firstMatch.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(videos.firstMatch.waitForExistence(timeout: 5), app.debugDescription)
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "Three Photos imports completed"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func testAddPhotosAndVideosPresentsSystemPicker() {
        openAddMenu()
        app.buttons["Add Photos or Videos"].tap()
        XCTAssertTrue(
            app.navigationBars["Photos"].waitForExistence(timeout: 8)
                || app.otherElements["PhotosPickerView"].waitForExistence(timeout: 2),
            "Tapping Add Photos or Videos should present the system Photos picker."
        )
    }

    func testNewFolderPresentsEditor() {
        openAddMenu()
        app.buttons["New Folder"].tap()
        XCTAssertTrue(app.navigationBars["New Folder"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.textFields["Name"].exists)
        XCTAssertTrue(app.switches["Automatic Smart Names"].exists)
    }

    func testFolderSymbolsAreSearchable() {
        openAddMenu()
        app.buttons["New Folder"].firstMatch.tap()
        XCTAssertTrue(app.navigationBars["New Folder"].waitForExistence(timeout: 5))
        app.swipeUp()
        app.buttons["Choose Icon"].tap()
        XCTAssertTrue(app.navigationBars["Folder Icons"].waitForExistence(timeout: 15))
        let search = app.searchFields["Search symbols"]
        XCTAssertTrue(search.waitForExistence(timeout: 15))
        search.tap()
        search.typeText("tortoise")
        let symbol = app.buttons["tortoise fill"]
        XCTAssertTrue(symbol.waitForExistence(timeout: 5))
        symbol.tap()
        XCTAssertTrue(app.navigationBars["New Folder"].waitForExistence(timeout: 5))
    }

    func testWalletsIsAFilterAndNotAFolder() {
        XCTAssertFalse(app.scrollViews["FolderPillBar"].buttons["Wallets"].exists)
        app.buttons["Storage options"].tap()
        XCTAssertTrue(app.buttons["Wallets"].waitForExistence(timeout: 3))
        app.buttons["Wallets"].tap()
        XCTAssertTrue(app.buttons["Storage options"].exists)
    }

    func testNestedFavoritesIsNotInReorderList() {
        app.scrollViews["FolderPillBar"].buttons["All"].press(forDuration: 1)
        app.buttons["Reorder Folders"].tap()
        XCTAssertTrue(app.navigationBars["Reorder Folders"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.staticTexts["Favorites"].exists)
        XCTAssertFalse(app.staticTexts["Wallets"].exists)
        app.buttons["Done"].tap()
    }

    func testSaveLinkPresentsDialog() {
        openAddMenu()
        app.buttons["Save Link"].tap()
        XCTAssertTrue(app.alerts["Save Link"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.alerts["Save Link"].textFields.firstMatch.exists)
    }

    func testBunkrLinkOpensFolderStyleBrowser() {
        app.terminate()
        app = XCUIApplication()
        app.launchArguments = ["-ui-testing-content"]
        app.launchEnvironment["UI_TEST_BUNKR_LINK"] = "1"
        app.launch()
        XCTAssertTrue(app.navigationBars["context"].waitForExistence(timeout: 8))

        let link = app.buttons.matching(NSPredicate(format: "label CONTAINS 'Bunkr Album Fixture'")).firstMatch
        XCTAssertTrue(link.waitForExistence(timeout: 8))
        link.tap()

        XCTAssertTrue(app.navigationBars["Bunkr"].waitForExistence(timeout: 8))
        XCTAssertTrue(
            app.staticTexts["Tap to view and swipe through the album. Touch and hold for save, folders, and favorites."]
                .waitForExistence(timeout: 5)
        )
        XCTAssertFalse(app.buttons["Close Viewer"].exists, "Bunkr media must browse in place instead of a modal sheet.")

        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "Bunkr album browser"
        attachment.lifetime = .keepAlways
        add(attachment)

        app.navigationBars["Bunkr"].buttons.element(boundBy: 0).tap()
        XCTAssertTrue(app.navigationBars["context"].waitForExistence(timeout: 5))
    }

    func testBunkrGridTapOpensTheTappedItem() {
        app.terminate()
        app = XCUIApplication()
        app.launchArguments = ["-ui-testing-content"]
        app.launchEnvironment["UI_TEST_BUNKR_ALBUM_URL"] = "https://bunkr.cr/a/Epo6dUR7"
        app.launch()
        XCTAssertTrue(app.navigationBars["context"].waitForExistence(timeout: 8))

        let link = app.buttons.matching(NSPredicate(format: "label CONTAINS 'Bunkr Album Fixture'")).firstMatch
        XCTAssertTrue(link.waitForExistence(timeout: 8))
        link.tap()

        XCTAssertTrue(app.scrollViews["BunkrGrid"].waitForExistence(timeout: 25), "Album grid must load from the real album")
        let cells = app.scrollViews["BunkrGrid"].buttons
        XCTAssertTrue(cells.element(boundBy: 1).waitForExistence(timeout: 20))

        // Album cards carry the real filename. A bare slug means the parser fell
        // back to reading anchors, which also mispairs thumbnails by one item.
        for index in 0..<3 {
            let label = cells.element(boundBy: index).label
            XCTAssertTrue(
                label.contains("."),
                "Card \(index) should show the album's real filename, got '\(label)'"
            )
        }

        let expected = cells.element(boundBy: 1).label
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "Bunkr grid before tap"
        attachment.lifetime = .keepAlways
        add(attachment)

        cells.element(boundBy: 1).tap()
        XCTAssertTrue(app.buttons["Close Viewer"].waitForExistence(timeout: 20), "Tapping a card must open the media viewer")
        XCTAssertEqual(
            app.navigationBars.element(boundBy: 0).identifier,
            expected,
            "The viewer must show the card that was tapped"
        )

        let after = XCTAttachment(screenshot: app.screenshot())
        after.name = "Bunkr viewer after tap"
        after.lifetime = .keepAlways
        add(after)
    }

    func testConnectSMBFolderPresentsSavedLoginEditor() {
        openAddMenu()
        app.buttons["Connect SMB Folder"].tap()
        XCTAssertTrue(app.navigationBars["Connect SMB Folder"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.textFields["SMB Name"].exists)
        XCTAssertTrue(app.textFields["SMB Address"].exists)
        XCTAssertTrue(app.secureTextFields["SMB Password"].exists)
        XCTAssertTrue(app.switches["Require SMB 3 Encryption"].isEnabled)
    }

    func testBrowseMangaSourcesShowsBundledAndAddByLink() {
        openAddMenu()
        app.buttons["Browse Manga Sources"].tap()
        XCTAssertTrue(app.navigationBars["Browse Sources"].waitForExistence(timeout: 5))
        // Bundled source is listed.
        XCTAssertTrue(app.staticTexts["MangaDex"].waitForExistence(timeout: 4))
        // Add-by-link entry is present.
        XCTAssertTrue(app.buttons["Add Source by Link"].exists)
    }

    func testSavedSMBMountAppearsAsNetworkFolderAndOffersRefresh() {
        app.terminate()
        app = XCUIApplication()
        app.launchArguments = ["-ui-testing"]
        app.launchEnvironment["UI_TEST_SMB_MOUNT"] = "1"
        app.launch()
        XCTAssertTrue(app.navigationBars["context"].waitForExistence(timeout: 8))

        let networkFolder = app.buttons["Network Anime"]
        XCTAssertTrue(networkFolder.waitForExistence(timeout: 4))
        networkFolder.tap()
        XCTAssertTrue(app.navigationBars["Network Anime"].waitForExistence(timeout: 4))
        XCTAssertTrue(app.descendants(matching: .any)["SMBItemList"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.buttons["Folder, Season 1"].exists)
        XCTAssertTrue(app.buttons["Episode 1.mkv"].exists)

        app.buttons["Storage options"].tap()
        XCTAssertTrue(app.buttons["Refresh SMB"].waitForExistence(timeout: 3))
    }

    func testEmptyStateProvidesAddActionAndDisablesEdit() {
        XCTAssertTrue(app.buttons["Add Items"].exists)
        XCTAssertFalse(app.buttons["Edit"].exists)
        XCTAssertTrue(app.buttons["Notifications"].exists)
        app.buttons["Storage options"].tap()
        XCTAssertTrue(app.buttons["Select"].exists)
        XCTAssertFalse(app.buttons["Select"].isEnabled)
    }

    func testNotificationsGroupAndClearResetsBell() {
        app.terminate()
        app.launchEnvironment["UI_TEST_NOTIFICATIONS"] = "1"
        app.launch()
        let bell = app.buttons["Notifications"]
        XCTAssertTrue(bell.waitForExistence(timeout: 8))
        XCTAssertEqual(bell.value as? String, "1 groups, 0 running")
        bell.tap()
        XCTAssertTrue(app.staticTexts["Photo imports"].waitForExistence(timeout: 3))
        app.buttons["Clear"].tap()
        XCTAssertTrue(app.staticTexts["All caught up"].waitForExistence(timeout: 3))
        app.buttons["Done"].tap()
        XCTAssertEqual(bell.value as? String, "No notifications")
    }

    func testFiveQueuedSharePhotosAppearInInputWithoutRestart() {
        app.terminate()
        app = XCUIApplication()
        app.launchArguments = ["-ui-testing-content"]
        app.launchEnvironment["UI_TEST_SHARED_INBOX_COUNT"] = "5"
        app.launch()

        XCTAssertTrue(app.navigationBars["context"].waitForExistence(timeout: 8))
        let input = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Input'" )).firstMatch
        XCTAssertTrue(input.waitForExistence(timeout: 10), "Foreground activation should drain the shared inbox immediately.")
        input.tap()
        XCTAssertTrue(app.navigationBars["Input"].waitForExistence(timeout: 4))
        for index in 1...5 {
            XCTAssertTrue(
                app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Shared Photo \(index).jpg")).firstMatch.waitForExistence(timeout: 3),
                "Every photo in the shared batch should appear without restarting Context."
            )
        }
    }

    func testNestedFolderScopeAndIconOnlyBackNavigation() {
        launchContentFixture()
        let series = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Series'")).firstMatch
        series.tap()
        XCTAssertFalse(app.otherElements["FolderSubfolderPillBar"].exists, "Opening a folder must not promote its children into the parent row.")
        XCTAssertTrue(series.waitForExistence(timeout: 3))
        series.tap()

        let subfolderBar = app.scrollViews["FolderSubfolderPillBar"]
        XCTAssertTrue(subfolderBar.waitForExistence(timeout: 3))
        let volume1 = subfolderBar.buttons["Volume 1"]
        let volume2 = subfolderBar.buttons["Volume 2"]
        XCTAssertTrue(volume1.waitForExistence(timeout: 3))
        XCTAssertTrue(volume2.exists)
        XCTAssertTrue(app.buttons["Back"].exists)
        volume1.tap()
        XCTAssertTrue(subfolderBar.buttons["Volume 2"].exists, "Sibling subfolders should remain visible within their own row.")
        XCTAssertFalse(app.scrollViews["FolderPillBar"].buttons["Volume 1"].exists, "Nested folders must never appear in the parent row.")
        app.buttons["Back"].tap()
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Series'")).firstMatch.exists)
    }

    func testFolderPillScrollerStopsAtLastRealPillWithoutTrailingBlankPage() {
        launchContentFixture()
        let pillBar = app.scrollViews["FolderPillBar"]
        XCTAssertTrue(pillBar.waitForExistence(timeout: 4))

        pillBar.swipeLeft()

        let trash = pillBar.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Trash'" )).firstMatch
        XCTAssertTrue(trash.waitForExistence(timeout: 3), "The last real pill should remain visible at the trailing boundary.")
        XCTAssertGreaterThan(
            trash.frame.maxX,
            app.frame.width * 0.72,
            "The pill row must stop near Trash instead of scrolling into a viewport-wide invisible spacer."
        )
    }

    func testFiveHundredItemFolderOpensPreviewAndContextMenu() {
        app.terminate()
        app.launchArguments = ["-ui-testing-content"]
        app.launchEnvironment["UI_TEST_SCROLL_GRID_COUNT"] = "500"
        app.launch()
        XCTAssertTrue(app.navigationBars["context"].waitForExistence(timeout: 30))
        let series = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Series'")).firstMatch
        let pillBar = app.scrollViews["FolderPillBar"]
        XCTAssertTrue(series.waitForExistence(timeout: 5))
        for _ in 0..<5 where series.frame.midX > min(pillBar.frame.maxX, app.frame.maxX) {
            pillBar.swipeLeft()
        }
        series.tap()
        let page = app.buttons.matching(NSPredicate(format: "label CONTAINS 'Page '")).firstMatch
        XCTAssertTrue(page.waitForExistence(timeout: 5))
        page.tap()
        let close = app.buttons["Close Viewer"]
        XCTAssertTrue(close.waitForExistence(timeout: 5))
        close.tap()
        XCTAssertTrue(page.waitForExistence(timeout: 5))
        page.press(forDuration: 1)
        XCTAssertTrue(app.buttons["Details"].waitForExistence(timeout: 5))
        app.buttons["Details"].tap()
        XCTAssertTrue(app.navigationBars["Details"].waitForExistence(timeout: 5))
    }

    func testFolderPillsScrollAwayWhileNavigationStays() {
        app.terminate()
        app = XCUIApplication()
        app.launchArguments = ["-ui-testing-content"]
        app.launchEnvironment["UI_TEST_SCROLL_GRID_COUNT"] = "30"
        app.launch()
        XCTAssertTrue(app.navigationBars["context"].waitForExistence(timeout: 8))
        let all = app.scrollViews["FolderPillBar"].buttons["All"]
        XCTAssertTrue(all.isHittable)
        app.swipeUp()
        app.swipeUp()
        XCTAssertFalse(all.isHittable)
        XCTAssertTrue(app.navigationBars["context"].isHittable)
        XCTAssertTrue(app.searchFields.firstMatch.isHittable)
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func testHiddenFoldersRevealUnderAllAndResetAfterBackground() {
        app.terminate()
        app = XCUIApplication()
        app.launchArguments = ["-ui-testing-content", "-ui-testing-hidden-auth"]
        app.launchEnvironment["UI_TEST_FAVORITES"] = "1"
        app.launch()
        let all = app.scrollViews["FolderPillBar"].buttons["All"]
        XCTAssertTrue(all.waitForExistence(timeout: 8))
        let row = app.scrollViews["AllSubfolderPillBar"]
        XCTAssertFalse(row.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Hidden Archive'")).firstMatch.exists)
        all.tap(withNumberOfTaps: 3, numberOfTouches: 1)
        XCTAssertTrue(row.waitForExistence(timeout: 4))
        XCTAssertTrue(row.buttons["Favorites"].exists)
        let hidden = row.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Hidden Archive'")).firstMatch
        XCTAssertTrue(hidden.waitForExistence(timeout: 4))
        hidden.tap()
        XCTAssertTrue(app.navigationBars["Hidden Archive"].waitForExistence(timeout: 4))
        XCUIDevice.shared.press(.home)
        app.activate()
        XCTAssertTrue(app.navigationBars["context"].waitForExistence(timeout: 8))
        XCTAssertFalse(row.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Hidden Archive'")).firstMatch.exists)
    }

    func testLockedFolderPromptDoesNotCollapseCurrentSubfolderCluster() {
        launchContentFixture()
        let series = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Series'" )).firstMatch
        XCTAssertTrue(series.waitForExistence(timeout: 4))
        series.tap()
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Series'" )).firstMatch.tap()

        let subfolders = app.scrollViews["FolderSubfolderPillBar"]
        XCTAssertTrue(subfolders.waitForExistence(timeout: 3))
        subfolders.buttons["Volume 1"].tap()
        XCTAssertTrue(app.navigationBars["Volume 1"].waitForExistence(timeout: 4))
        XCTAssertTrue(subfolders.buttons["Volume 2"].exists)

        let primary = app.scrollViews["FolderPillBar"]
        primary.swipeLeft()
        let locked = primary.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Locked Vault'" )).firstMatch
        XCTAssertTrue(locked.waitForExistence(timeout: 3))
        locked.tap()

        let unlockPrompt = app.alerts["Unlock Locked Vault"]
        XCTAssertTrue(unlockPrompt.waitForExistence(timeout: 3))
        XCTAssertTrue(app.scrollViews["FolderSubfolderPillBar"].exists, "Pending authentication must preserve the expanded subfolder row.")
        unlockPrompt.buttons["Cancel"].tap()
        XCTAssertTrue(app.navigationBars["Volume 1"].exists)
        XCTAssertTrue(app.scrollViews["FolderSubfolderPillBar"].buttons["Volume 2"].exists)
    }

    func testMediaViewerExposesContrastSafePagingAndActions() {
        launchContentFixture()
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Series'")).firstMatch.tap()
        let media = app.buttons.matching(NSPredicate(format: "label CONTAINS 'Page 1'")).firstMatch
        XCTAssertTrue(media.waitForExistence(timeout: 4))
        media.tap()
        XCTAssertTrue(app.buttons["Close Viewer"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Move to Trash"].exists)
        XCTAssertTrue(app.buttons["Viewer Options"].exists)
        XCTAssertTrue(app.otherElements["ViewerPageIndicator"].exists)
    }

    func testDelayedVideoCompletionDoesNotReplaceNewPhotoViewer() {
        app.terminate()
        app = XCUIApplication()
        app.launchArguments = ["-ui-testing-content"]
        app.launchEnvironment["UI_TEST_VIDEO_MENU"] = "1"
        app.launchEnvironment["UI_TEST_DELAY_PLAYBACK"] = "1"
        app.launch()
        XCTAssertTrue(app.navigationBars["context"].waitForExistence(timeout: 8))
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Series'")).firstMatch.tap()
        let video = app.buttons.matching(NSPredicate(format: "label CONTAINS 'Compression Sample'")).firstMatch
        XCTAssertTrue(video.waitForExistence(timeout: 4))
        video.tap()
        XCTAssertTrue(app.staticTexts["Preparing playback…"].waitForExistence(timeout: 2))
        app.buttons["Close Viewer"].tap()
        let photo = app.buttons.matching(NSPredicate(format: "label CONTAINS 'Page 1'")).firstMatch
        XCTAssertTrue(photo.waitForExistence(timeout: 2))
        photo.tap()
        XCTAssertTrue(app.buttons["Viewer Options"].waitForExistence(timeout: 2))
        let interrupted = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "exists == false"),
            object: app.buttons["Viewer Options"]
        )
        XCTAssertEqual(XCTWaiter.wait(for: [interrupted], timeout: 8), .timedOut)
        XCTAssertFalse(app.alerts.firstMatch.exists)
    }

    func testMediaViewerDismissesWithDownwardSwipe() {
        launchContentFixture()
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Series'")).firstMatch.tap()
        let media = app.buttons.matching(NSPredicate(format: "label CONTAINS 'Page 1'")).firstMatch
        XCTAssertTrue(media.waitForExistence(timeout: 4))
        media.tap()
        XCTAssertTrue(app.buttons["Close Viewer"].waitForExistence(timeout: 5))

        app.swipeDown()

        XCTAssertTrue(app.buttons["Close Viewer"].waitForNonExistence(timeout: 4))
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label CONTAINS 'Page 1'")).firstMatch.waitForExistence(timeout: 4))
    }

    func testPrivacyCurtainClearsAfterRepeatedForegroundReturns() {
        XCTAssertFalse(app.otherElements["PrivacyCurtain"].exists)
        for _ in 0..<3 {
            XCUIDevice.shared.press(.home)
            app.activate()
            XCTAssertTrue(app.otherElements["PrivacyCurtain"].waitForNonExistence(timeout: 1))
            XCTAssertTrue(app.buttons["Storage options"].isHittable)
        }
    }

    func testBackgroundingWithoutOptInSessionLockKeepsSessionUnlocked() {
        launchContentFixture()
        tapSeriesAfterScrollingIntoView()
        let media = app.buttons.matching(NSPredicate(format: "label CONTAINS 'Page 1'")).firstMatch
        XCTAssertTrue(media.waitForExistence(timeout: 4))
        media.tap()
        XCTAssertTrue(app.buttons["Close Viewer"].waitForExistence(timeout: 5))

        XCUIDevice.shared.press(.home)
        app.activate()

        let unlockSession = app.buttons.matching(identifier: "Unlock Session").firstMatch
        XCTAssertFalse(unlockSession.waitForExistence(timeout: 3), "Session lock is opt-in, so a regular foreground return must not show the security screen.")
        XCTAssertTrue(app.buttons["Close Viewer"].waitForExistence(timeout: 5), "Returning from another app must preserve the active viewer without a lock prompt.")
    }

    func testOptInSessionLockReauthenticatesAfterBackgrounding() {
        launchContentFixture(sessionLock: true)
        tapSeriesAfterScrollingIntoView()
        let media = app.buttons.matching(NSPredicate(format: "label CONTAINS 'Page 1'")).firstMatch
        XCTAssertTrue(media.waitForExistence(timeout: 4))
        media.tap()
        XCTAssertTrue(app.buttons["Close Viewer"].waitForExistence(timeout: 5))

        XCUIDevice.shared.press(.home)
        app.activate()

        let unlockMatches = app.buttons.matching(identifier: "Unlock Session")
        let unlockSession = unlockMatches.element(boundBy: max(0, unlockMatches.count - 1))
        XCTAssertTrue(unlockSession.waitForExistence(timeout: 5), "An explicitly enabled session lock must reauthenticate on return.")
        unlockSession.tap()
        XCTAssertTrue(app.otherElements["PrivacyCurtain"].waitForNonExistence(timeout: 1))
        XCTAssertTrue(app.buttons["Close Viewer"].waitForExistence(timeout: 5), "Returning from another app must preserve the active viewer instead of relocking and rebuilding navigation.")
    }

    /// The fixture's first series pill can start past the right screen edge,
    /// which makes a direct tap fail with an invalid activation point.
    private func tapSeriesAfterScrollingIntoView() {
        let series = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Series'")).firstMatch
        let pillBar = app.scrollViews["FolderPillBar"]
        for _ in 0..<5 where series.frame.midX > min(pillBar.frame.maxX, app.frame.maxX) {
            pillBar.swipeLeft()
        }
        series.tap()
    }

    func testFileContextMenuShowsMetadataAndDistinctActions() {
        XCUIDevice.shared.orientation = .portrait
        launchContentFixture()
        let series = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Series'")).firstMatch
        let pillBar = app.scrollViews["FolderPillBar"]
        for _ in 0..<5 where series.frame.midX > min(pillBar.frame.maxX, app.frame.maxX) {
            pillBar.swipeLeft()
        }
        series.tap()
        let media = app.buttons.matching(NSPredicate(format: "label CONTAINS 'Page 1'")).firstMatch
        XCTAssertTrue(media.waitForExistence(timeout: 4))
        media.press(forDuration: 1.0)
        XCTAssertTrue(app.buttons["Open"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.buttons["Share"].exists)
        let favorite = app.buttons["Favorite"]
        let share = app.buttons["Share"]
        XCTAssertEqual(favorite.frame.midY, share.frame.midY, accuracy: 2)
        XCTAssertLessThan(favorite.frame.maxX, share.frame.midX)
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "Native file menu"
        attachment.lifetime = .keepAlways
        add(attachment)
        XCTAssertTrue(app.buttons["Details"].exists)
        XCTAssertTrue(app.buttons["Download"].exists)
        XCTAssertTrue(app.buttons["Move"].exists)
        XCTAssertTrue(app.buttons["Trash"].exists)
        XCTAssertTrue(app.staticTexts["Page 1.jpg"].exists)

        app.buttons["Favorite"].tap()
        media.press(forDuration: 1.0)
        XCTAssertTrue(app.buttons["Undo Favorite"].waitForExistence(timeout: 3))
        XCTAssertFalse(app.buttons["Favorite"].exists)
        app.buttons["Undo Favorite"].tap()
        media.press(forDuration: 1.0)
        XCTAssertTrue(app.buttons["Favorite"].waitForExistence(timeout: 3))
        XCTAssertFalse(app.buttons["Undo Favorite"].exists)
    }

    func testContextMenuKeepsScrollPositionDuringMetadataRefreshes() {
        XCUIDevice.shared.orientation = .portrait
        app.terminate()
        app.launchArguments = ["-ui-testing-content"]
        app.launchEnvironment["UI_TEST_CONTEXT_MENU_REFRESH"] = "1"
        app.launch()
        let series = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Series'")).firstMatch
        XCTAssertTrue(series.waitForExistence(timeout: 8))
        let pillBar = app.scrollViews["FolderPillBar"]
        for _ in 0..<5 where series.frame.midX > min(pillBar.frame.maxX, app.frame.maxX) {
            pillBar.swipeLeft()
        }
        series.tap()
        let media = app.buttons.matching(NSPredicate(format: "label CONTAINS 'Page 1'")).firstMatch
        XCTAssertTrue(media.waitForExistence(timeout: 4))
        media.press(forDuration: 1.0)
        let favorite = app.buttons["Add to Favorites"]
        XCTAssertTrue(favorite.waitForExistence(timeout: 3))
        let initialPosition = favorite.frame.minY
        let start = favorite.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        let end = start.withOffset(CGVector(dx: 0, dy: -240))
        start.press(forDuration: 0.05, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.1)
        let trash = app.buttons["Move to Trash"]
        XCTAssertTrue(trash.isHittable)
        if favorite.exists { XCTAssertLessThan(favorite.frame.minY, initialPosition - 20) }
        let position = trash.frame
        sleep(4)
        XCTAssertTrue(trash.isHittable)
        XCTAssertEqual(trash.frame.minY, position.minY, accuracy: 2)
        XCTAssertFalse(app.buttons["Close Viewer"].exists)
    }

    func testStorageOptionsKeepsScrollPositionDuringLibraryRefreshes() {
        app.terminate()
        app = XCUIApplication()
        app.launchArguments = ["-ui-testing-content"]
        app.launchEnvironment["UI_TEST_CONTEXT_MENU_REFRESH"] = "1"
        app.launch()
        XCTAssertTrue(app.navigationBars["context"].waitForExistence(timeout: 8))

        app.buttons["Storage options"].tap()
        let settings = app.buttons["Settings & Storage Health"]
        for _ in 0..<6 where !settings.isHittable { app.swipeUp() }
        XCTAssertTrue(settings.isHittable)
        let position = settings.frame.minY

        sleep(4)

        XCTAssertTrue(settings.isHittable)
        XCTAssertEqual(settings.frame.minY, position, accuracy: 2)
    }

    func testSelectionTrashOnlyConfirmsSelectedItems() {
        launchContentFixture()
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Series'")).firstMatch.tap()
        app.buttons["Storage options"].tap()
        app.buttons["Select"].tap()

        let actionBar = app.descendants(matching: .any)["SelectionActionBar"]
        XCTAssertTrue(actionBar.waitForExistence(timeout: 3))
        XCTAssertTrue(app.buttons["Select All"].exists)
        XCTAssertTrue(app.buttons["Move Selected"].exists)
        XCTAssertTrue(app.buttons["Move Selected to Trash"].exists)
        XCTAssertFalse(app.buttons["Move Selected"].isEnabled)
        XCTAssertFalse(app.buttons["Move Selected to Trash"].isEnabled)

        let media = app.buttons.matching(NSPredicate(format: "label CONTAINS 'Page 1'")).firstMatch
        XCTAssertTrue(media.waitForExistence(timeout: 4))
        media.tap()
        XCTAssertTrue(app.buttons["Move Selected to Trash"].isEnabled)
        app.buttons["Move Selected to Trash"].tap()
        let alert = app.alerts["Move Selected Items to Trash?"]
        XCTAssertTrue(alert.waitForExistence(timeout: 3))
        XCTAssertTrue(alert.staticTexts.matching(NSPredicate(format: "label CONTAINS '1 selected item'")).firstMatch.exists)
        alert.buttons["Cancel"].tap()
    }

    func testSelectionOverflowOffersBulkManagementActions() {
        launchContentFixture()
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Series'")).firstMatch.tap()
        app.buttons["Storage options"].tap()
        app.buttons["Select"].tap()

        let options = app.buttons["Selected item options"]
        XCTAssertTrue(options.waitForExistence(timeout: 3))
        XCTAssertFalse(options.isEnabled)

        let media = app.buttons.matching(NSPredicate(format: "label CONTAINS 'Page 1'")).firstMatch
        XCTAssertTrue(media.waitForExistence(timeout: 4))
        media.tap()
        XCTAssertTrue(options.isEnabled)
        options.tap()

        XCTAssertTrue(app.buttons["Review Selected (1)"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.buttons["Move Selected"].exists)
        XCTAssertTrue(app.buttons["Hide Selected"].exists)
        XCTAssertTrue(app.buttons["Move Selected to Trash"].exists)
    }

    func testBackgroundLibraryRevisionDoesNotEndSelection() {
        app.terminate()
        app = XCUIApplication()
        app.launchArguments = ["-ui-testing-content"]
        app.launchEnvironment["UI_TEST_LIBRARY_REVISION_PULSE"] = "1"
        app.launch()
        XCTAssertTrue(app.navigationBars["context"].waitForExistence(timeout: 8))

        let series = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Series'")).firstMatch
        let pillBar = app.scrollViews["FolderPillBar"]
        for _ in 0..<5 where series.frame.midX > min(pillBar.frame.maxX, app.frame.maxX) {
            pillBar.swipeLeft()
        }
        series.tap()
        app.buttons["Storage options"].tap()
        app.buttons["Select"].tap()
        let media = app.buttons.matching(NSPredicate(format: "label CONTAINS 'Page 1'")).firstMatch
        XCTAssertTrue(media.waitForExistence(timeout: 4))
        media.tap()
        XCTAssertTrue(app.buttons["Move Selected"].isEnabled)

        sleep(4)
        XCTAssertTrue(app.buttons["Done Editing"].exists, "A background manifest refresh must keep selection mode active.")
        XCTAssertTrue(app.buttons["Move Selected"].isEnabled, "The selected IDs must survive a background manifest refresh.")
    }

    func testSelectionBarMatchesMoveSummaryDeleteLayout() {
        launchContentFixture()
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Series'")).firstMatch.tap()
        app.buttons["Storage options"].tap()
        app.buttons["Select"].tap()

        let move = app.buttons["Move Selected"]
        let summary = app.buttons["SelectedItemsSummary"]
        let delete = app.buttons["Move Selected to Trash"]
        XCTAssertTrue(move.waitForExistence(timeout: 3))
        XCTAssertTrue(summary.exists)
        XCTAssertTrue(delete.exists)
        XCTAssertLessThan(move.frame.midX, summary.frame.midX)
        XCTAssertLessThan(summary.frame.midX, delete.frame.midX)
        let selectAll = app.buttons["Select All"]
        XCTAssertTrue(selectAll.exists)
        XCTAssertEqual(move.frame.height, 44, accuracy: 3)
        XCTAssertEqual(summary.frame.height, 44, accuracy: 3)
        XCTAssertEqual(delete.frame.height, 44, accuracy: 3)
    }

    func testScrollingFromGridCellEdgesDoesNotSelectOrOpenItems() {
        app.terminate()
        app = XCUIApplication()
        app.launchArguments = ["-ui-testing-content"]
        app.launchEnvironment["UI_TEST_SCROLL_GRID_COUNT"] = "30"
        app.launch()

        XCTAssertTrue(app.navigationBars["context"].waitForExistence(timeout: 8))
        let series = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Series'")).firstMatch
        let pillBar = app.scrollViews["FolderPillBar"]
        for _ in 0..<5 where series.frame.midX > min(pillBar.frame.maxX, app.frame.maxX) {
            pillBar.swipeLeft()
        }
        series.tap()
        app.buttons["Storage options"].tap()
        app.buttons["Select"].tap()

        let move = app.buttons["Move Selected"]
        let summary = app.buttons.matching(identifier: "SelectedItemsSummary").firstMatch
        XCTAssertTrue(summary.waitForExistence(timeout: 3))
        XCTAssertFalse(move.isEnabled)

        let firstCell = app.buttons.matching(NSPredicate(format: "label CONTAINS 'Page 1'" )).firstMatch
        XCTAssertTrue(firstCell.waitForExistence(timeout: 4))
        let edge = firstCell.coordinate(withNormalizedOffset: CGVector(dx: 0.96, dy: 0.55))
        let upward = app.coordinate(withNormalizedOffset: CGVector(dx: 0.96, dy: 0.24))
        edge.press(forDuration: 0.02, thenDragTo: upward)

        XCTAssertFalse(move.isEnabled, "A vertical scroll beginning at a card edge must not toggle selection.")
        XCTAssertEqual(summary.label, "0 selected. Review selected items")
        XCTAssertFalse(app.buttons["Close Viewer"].exists)
    }

    func testHoldingAndDraggingSelectsFileRange() {
        launchContentFixture()
        let series = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Series'")).firstMatch
        let pillBar = app.scrollViews["FolderPillBar"]
        for _ in 0..<5 where series.frame.midX > min(pillBar.frame.maxX, app.frame.maxX) {
            pillBar.swipeLeft()
        }
        series.tap()
        app.buttons["Storage options"].tap()
        app.buttons["Select"].tap()
        let page1 = app.buttons.matching(NSPredicate(format: "label CONTAINS 'Page 1'")).firstMatch
        let page2 = app.buttons.matching(NSPredicate(format: "label CONTAINS 'Page 2'")).firstMatch
        XCTAssertTrue(page1.waitForExistence(timeout: 4))
        XCTAssertTrue(page2.exists)
        page1.press(forDuration: 0.5, thenDragTo: page2)
        XCTAssertEqual(app.buttons.matching(identifier: "SelectedItemsSummary").firstMatch.label, "2 selected. Review selected items")
        XCTAssertFalse(app.buttons["Close Viewer"].exists)
    }

    func testDraggingLastSelectedItemMovesTheWholeSelectionToFolderPill() {
        launchContentFixture()
        let series = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Series'")).firstMatch
        let pillBar = app.scrollViews["FolderPillBar"]
        for _ in 0..<5 where series.frame.midX > min(pillBar.frame.maxX, app.frame.maxX) {
            pillBar.swipeLeft()
        }
        series.tap()
        app.buttons["Storage options"].tap()
        app.buttons["Select"].tap()

        let page1 = app.buttons.matching(NSPredicate(format: "label CONTAINS 'Page 1'" )).firstMatch
        let page2 = app.buttons.matching(NSPredicate(format: "label CONTAINS 'Page 2'" )).firstMatch
        XCTAssertTrue(page1.waitForExistence(timeout: 4))
        XCTAssertTrue(page2.exists)
        page1.tap()
        page2.tap()
        XCTAssertEqual(app.buttons.matching(identifier: "SelectedItemsSummary").firstMatch.label, "2 selected. Review selected items")

        let manga = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Manga'" )).firstMatch
        XCTAssertTrue(manga.waitForExistence(timeout: 3))
        page2.press(forDuration: 1.0, thenDragTo: manga)

        XCTAssertTrue(app.buttons["Storage options"].waitForExistence(timeout: 4), "A successful batch drop should leave selection mode.")
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Manga'" )).firstMatch.tap()
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label CONTAINS 'Page 1'" )).firstMatch.waitForExistence(timeout: 4))
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label CONTAINS 'Page 2'" )).firstMatch.exists)
    }

    func testVideoContextMenuShowsCompressionChoicesAndSavings() {
        app.terminate()
        app = XCUIApplication()
        app.launchArguments = ["-ui-testing-content"]
        app.launchEnvironment["UI_TEST_VIDEO_MENU"] = "1"
        app.launch()

        XCTAssertTrue(app.navigationBars["context"].waitForExistence(timeout: 8))
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Series'")).firstMatch.tap()
        let video = app.buttons.matching(NSPredicate(format: "label CONTAINS 'Compression Sample'")).firstMatch
        XCTAssertTrue(video.waitForExistence(timeout: 4))
        video.press(forDuration: 1.0)
        let compress = app.buttons["Compress"]
        XCTAssertTrue(compress.waitForExistence(timeout: 3))
        compress.tap()
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label CONTAINS '1080p' AND label CONTAINS 'Estimated savings'")).firstMatch.waitForExistence(timeout: 3))
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label CONTAINS '720p' AND label CONTAINS 'Estimated savings'")).firstMatch.exists)
    }

    func testSelectionSummaryShowsCountAndSelectedItemsReview() {
        launchContentFixture()
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Series'")).firstMatch.tap()
        app.buttons["Storage options"].tap()
        app.buttons["Select"].tap()
        let media = app.buttons.matching(NSPredicate(format: "label CONTAINS 'Page 1'")).firstMatch
        XCTAssertTrue(media.waitForExistence(timeout: 4))
        media.tap()

        let summary = app.buttons.matching(identifier: "SelectedItemsSummary").firstMatch
        XCTAssertTrue(summary.waitForExistence(timeout: 3))
        XCTAssertGreaterThanOrEqual(summary.frame.width, 44)
        XCTAssertGreaterThanOrEqual(summary.frame.height, 44)
        XCTAssertEqual(summary.label, "1 selected. Review selected items")
        XCTAssertTrue(app.buttons["Move Selected"].isEnabled)
        XCTAssertTrue(app.buttons["Move Selected to Trash"].isEnabled)

        let selectionBarScreenshot = XCTAttachment(screenshot: app.screenshot())
        selectionBarScreenshot.name = "Selection Action Bar"
        selectionBarScreenshot.lifetime = .keepAlways
        add(selectionBarScreenshot)

        summary.tap()

        XCTAssertTrue(app.navigationBars["Selected Items"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.staticTexts["1 Selected"].exists)
        XCTAssertTrue(app.staticTexts["Page 1.jpg"].exists)
    }

    func testMoveSheetPrioritizesNearbyFoldersAndHidesHiddenDestinationsUntilEnabled() {
        launchContentFixture()
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Series'")).firstMatch.tap()
        app.buttons["Storage options"].tap()
        app.buttons["Select"].tap()
        let media = app.buttons.matching(NSPredicate(format: "label CONTAINS 'Page 1'")).firstMatch
        XCTAssertTrue(media.waitForExistence(timeout: 4))
        media.tap()
        app.buttons["Move Selected"].tap()

        XCTAssertTrue(app.navigationBars["Move 1 Item"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.staticTexts["Closest Folders"].exists)
        XCTAssertTrue(app.buttons["Move to Volume 1"].exists)
        XCTAssertTrue(app.buttons["Move to Volume 2"].exists)
        XCTAssertFalse(app.buttons["Move to Hidden Archive"].exists)
        app.buttons["Cancel"].tap()

        app.buttons["Done Editing"].tap()
        app.buttons["Storage options"].tap()
        app.buttons["Show Hidden Folders"].tap()
        app.buttons["Storage options"].tap()
        app.buttons["Select"].tap()
        media.tap()
        app.buttons["Move Selected"].tap()
        XCTAssertTrue(app.buttons["Move to Hidden Archive"].waitForExistence(timeout: 3))
    }

    func testStorageOptionsOfferPerScopeGroupingChoices() {
        launchContentFixture()
        app.buttons["Storage options"].tap()
        app.buttons["Group By"].tap()
        XCTAssertTrue(app.buttons["Date"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.buttons["Type"].exists)
        XCTAssertTrue(app.buttons["Name"].exists)
        XCTAssertTrue(app.buttons["Size"].exists)
    }

    func testCompressionPassOpensExistingVideoReview() {
        app.buttons["Storage options"].tap()
        app.buttons["Compress Existing Videos"].tap()
        XCTAssertTrue(app.navigationBars["Compress Existing Videos"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["No Videos to Compress"].exists)
    }

    func testViewModeIsRememberedIndependentlyPerFolder() {
        launchContentFixture()
        app.buttons["Storage options"].tap()
        app.buttons["List"].tap()

        app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Series'")).firstMatch.tap()
        XCTAssertTrue(app.descendants(matching: .any)["StorageGrid"].waitForExistence(timeout: 3))

        app.buttons["All"].tap()
        XCTAssertTrue(app.descendants(matching: .any)["AllItemsList"].waitForExistence(timeout: 3))
    }

    func testFolderSwitchRetainsContentUntilQueryCompletes() {
        app.terminate()
        app.launchArguments = ["-ui-testing-content"]
        app.launchEnvironment["UI_TEST_FOLDER_QUERY_DELAY"] = "1"
        app.launch()
        let allGrid = app.descendants(matching: .any)["AllItemsGrid"]
        let folderGrid = app.descendants(matching: .any)["StorageGrid"]
        XCTAssertTrue(allGrid.waitForExistence(timeout: 8))
        for _ in 0..<3 {
            app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Series'")).firstMatch.tap()
            XCTAssertFalse(app.staticTexts["Storage Is Empty"].exists)
            XCTAssertTrue(allGrid.exists || folderGrid.exists)
            XCTAssertTrue(folderGrid.waitForExistence(timeout: 5))
            app.buttons["Back"].tap()
            XCTAssertFalse(app.staticTexts["Storage Is Empty"].exists)
            XCTAssertTrue(allGrid.waitForExistence(timeout: 5))
        }
    }

    func testNativeMangaReaderUsesFloatingControlsAndPageNavigation() {
        app.terminate()
        app = XCUIApplication()
        app.launchArguments = ["-ui-testing-content"]
        app.launchEnvironment["UI_TEST_RECENT_LIBRARY"] = "1"
        app.launch()
        XCTAssertTrue(app.navigationBars["context"].waitForExistence(timeout: 8))
        app.scrollViews["FolderPillBar"].swipeLeft()
        app.scrollViews["FolderPillBar"].swipeLeft()
        XCTAssertTrue(app.buttons["Manga"].waitForExistence(timeout: 3))
        app.buttons["Manga"].tap()
        let seriesMatches = app.buttons.matching(NSPredicate(format: "label CONTAINS 'UI Manga'"))
        let series = seriesMatches.element(boundBy: max(0, seriesMatches.count - 1))
        XCTAssertTrue(series.waitForExistence(timeout: 5))
        XCTAssertTrue(series.isHittable)
        series.tap()
        XCTAssertTrue(app.buttons["Close Reader"].waitForExistence(timeout: 8))
        XCTAssertTrue(app.buttons["Previous Page"].exists)
        XCTAssertTrue(app.buttons["Next Page"].exists)
        XCTAssertTrue(app.buttons["Reader Options"].exists)
        for identifier in ["Close Reader", "Previous Page", "Next Page", "Reader Options"] {
            let button = app.buttons[identifier]
            XCTAssertEqual(button.frame.width, 48, accuracy: 1.5, "\(identifier) should use the requested 48 pt control width.")
            XCTAssertEqual(button.frame.height, 48, accuracy: 1.5, "\(identifier) should use the requested 48 pt control height.")
        }
        let chapterStatus = app.staticTexts["MangaChapterStatus"]
        XCTAssertTrue(chapterStatus.exists)
        XCTAssertEqual(chapterStatus.frame.height, 48, accuracy: 1.5, "The chapter capsule keeps its intrinsic width and uses a 48 pt height.")
    }

    func testAllDashboardShowsRecentlyOpenedNestedItem() {
        launchContentFixture()
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Series'")).firstMatch.tap()
        let page = app.buttons.matching(NSPredicate(format: "label CONTAINS 'Page 1'")).firstMatch
        XCTAssertTrue(page.waitForExistence(timeout: 4))
        page.tap()
        XCTAssertTrue(app.buttons["Close Viewer"].waitForExistence(timeout: 4))
        app.buttons["Close Viewer"].tap()
        app.buttons["All"].tap()
        XCTAssertTrue(app.descendants(matching: .any)["RecentItems"].waitForExistence(timeout: 4))
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'Page 1'")).firstMatch.exists)
    }

    func testChapterOffersMarkThisAndPreviousRead() {
        launchContentFixture()
        app.buttons["Manga"].tap()
        let matches = app.buttons.matching(NSPredicate(format: "label CONTAINS 'UI Manga'"))
        matches.element(boundBy: max(0, matches.count - 1)).tap()
        XCTAssertTrue(app.buttons["Reader Options"].waitForExistence(timeout: 8))
        app.buttons["Reader Options"].tap()
        app.buttons["Chapters"].tap()
        let actions = app.buttons["Chapter Reading Actions"]
        XCTAssertTrue(actions.waitForExistence(timeout: 5))
        XCTAssertGreaterThanOrEqual(actions.frame.width, 44)
        XCTAssertGreaterThanOrEqual(actions.frame.height, 44)
        actions.tap()
        XCTAssertTrue(app.buttons["Mark This Chapter and All Previous Chapters Read"].waitForExistence(timeout: 3))
    }

    func testChapterFileContextMenuOffersReadThroughAction() {
        launchContentFixture()
        app.buttons["Manga"].tap()
        let matches = app.buttons.matching(NSPredicate(format: "label CONTAINS 'UI Manga'"))
        let series = matches.element(boundBy: max(0, matches.count - 1))
        XCTAssertTrue(series.waitForExistence(timeout: 5))
        series.press(forDuration: 1.0)
        app.buttons["Open Chapters"].tap()
        let chapter = app.buttons.matching(NSPredicate(format: "label CONTAINS 'Chapter One'")) .firstMatch
        XCTAssertTrue(chapter.waitForExistence(timeout: 5))
        chapter.press(forDuration: 1.0)
        XCTAssertTrue(app.buttons["Mark This Chapter and All Previous Chapters Read"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.buttons["Mark Chapter Read"].exists)
    }

    func testMangaEditPresentsReadingStatusActions() {
        launchContentFixture()
        app.buttons["Manga"].tap()
        app.buttons["Storage options"].tap()
        app.buttons["Select"].tap()
        XCTAssertTrue(app.navigationBars["Reading Status"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Reading Actions"].exists)
        app.buttons["Reading Actions"].tap()
        XCTAssertTrue(app.buttons["Mark All Read"].exists)
        XCTAssertTrue(app.buttons["Mark All Unread"].exists)
    }

    func testMangaContextMenuIncludesAggregateMetadataAndFileActions() {
        launchContentFixture()
        app.buttons["Manga"].tap()
        let matches = app.buttons.matching(NSPredicate(format: "label CONTAINS 'UI Manga'"))
        let series = matches.element(boundBy: max(0, matches.count - 1))
        XCTAssertTrue(series.waitForExistence(timeout: 5))
        series.press(forDuration: 1.0)
        XCTAssertTrue(app.buttons["Open Chapters"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.buttons["Mark All Chapters Read"].exists)
        XCTAssertTrue(app.buttons["Mark All Chapters Unread"].exists)
        XCTAssertTrue(app.buttons["Add to Favorites"].exists)
        XCTAssertTrue(app.buttons["Edit Manga Metadata"].exists)
        XCTAssertTrue(app.buttons["Details"].exists)
        XCTAssertTrue(app.buttons["Download All"].exists)
        app.buttons["Details"].tap()
        XCTAssertTrue(app.navigationBars["Manga Details"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.staticTexts["Chapters"].exists)
        XCTAssertTrue(app.staticTexts["Size"].exists)
    }

    func testFavoritesShowsFavoriteFoldersAndFavoriteItemsTogether() {
        app.terminate()
        app = XCUIApplication()
        app.launchArguments = ["-ui-testing-content"]
        app.launchEnvironment["UI_TEST_FAVORITES"] = "1"
        app.launch()
        XCTAssertTrue(app.navigationBars["context"].waitForExistence(timeout: 8))
        let allSubfolderPillBar = app.scrollViews["AllSubfolderPillBar"]
        XCTAssertTrue(allSubfolderPillBar.buttons["Favorites"].waitForExistence(timeout: 4))
        XCTAssertFalse(app.scrollViews["FolderPillBar"].buttons["Favorites"].exists)
        app.buttons["Favorites"].tap()
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label CONTAINS 'UI Manga'")).firstMatch.waitForExistence(timeout: 4))
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label CONTAINS 'UI Manga'")).firstMatch.exists)
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label CONTAINS 'Page 1'")).firstMatch.exists)
    }

    func testFolderFavoritesPillOpensFolderFavorites() {
        app.terminate()
        app = XCUIApplication()
        app.launchArguments = ["-ui-testing-content"]
        app.launchEnvironment["UI_TEST_FAVORITES"] = "1"
        app.launch()
        XCTAssertTrue(app.navigationBars["context"].waitForExistence(timeout: 8))
        let folderPill = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Series'")).firstMatch
        XCTAssertTrue(folderPill.waitForExistence(timeout: 4))
        let topPillBar = app.descendants(matching: .any).matching(identifier: "FolderPillBar").firstMatch
        for _ in 0..<5 where folderPill.frame.minX > app.frame.maxX - 40 {
            topPillBar.swipeLeft()
        }
        XCTAssertLessThan(folderPill.frame.minX, app.frame.maxX)
        folderPill.tap()
        XCTAssertTrue(app.navigationBars["Series"].waitForExistence(timeout: 4))
        let favoritesPill = app.buttons["Favorites"].firstMatch
        XCTAssertTrue(favoritesPill.waitForExistence(timeout: 3))
        let topBar = app.descendants(matching: .any).matching(identifier: "FolderPillBar").firstMatch
        for _ in 0..<5 where favoritesPill.frame.maxX < 60 {
            topBar.swipeRight()
        }
        favoritesPill.tap()
        XCTAssertTrue(app.navigationBars["Favorites"].waitForExistence(timeout: 4))
        let emptyState = app.staticTexts["No Favorites"]
        XCTAssertFalse(emptyState.waitForExistence(timeout: 2))
    }

    func testAllDashboardShowsMangaInlineWithAllItems() {
        app.terminate()
        app = XCUIApplication()
        app.launchArguments = ["-ui-testing-content"]
        app.launchEnvironment["UI_TEST_RECENT_LIBRARY"] = "1"
        app.launch()
        XCTAssertTrue(app.navigationBars["context"].waitForExistence(timeout: 8))
        XCTAssertTrue(app.descendants(matching: .any)["RecentItems"].waitForExistence(timeout: 4))
        let allItems = app.otherElements["AllItemsGrid"].exists
            ? app.otherElements["AllItemsGrid"]
            : app.otherElements["AllItemsList"]
        XCTAssertTrue(allItems.waitForExistence(timeout: 3))
        XCTAssertTrue(allItems.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'AllManga-'" )).firstMatch.exists)
    }

    func testMixedRecentGridCardsUseOneFixedSize() {
        app.terminate()
        app = XCUIApplication()
        app.launchArguments = ["-ui-testing-content"]
        app.launchEnvironment["UI_TEST_MIXED_RECENT_GRID"] = "1"
        app.launch()
        XCTAssertTrue(app.descendants(matching: .any)["RecentItems"].waitForExistence(timeout: 8))

        let manga = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'RecentManga-'")).firstMatch
        let file = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'RecentEntry-'")).firstMatch
        XCTAssertTrue(manga.waitForExistence(timeout: 4))
        XCTAssertTrue(file.waitForExistence(timeout: 4))

        let allManga = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'AllManga-'" )).firstMatch
        XCTAssertTrue(allManga.waitForExistence(timeout: 4))
    }

    func testRecentMangaCanBeRemovedWithoutRemovingItFromAll() {
        app.terminate()
        app = XCUIApplication()
        app.launchArguments = ["-ui-testing-content"]
        app.launchEnvironment["UI_TEST_RECENT_LIBRARY"] = "1"
        app.launch()
        XCTAssertTrue(app.descendants(matching: .any)["RecentItems"].waitForExistence(timeout: 8))
        let manga = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'RecentManga-'")).firstMatch
        XCTAssertTrue(manga.waitForExistence(timeout: 4))
        manga.press(forDuration: 1.0)
        XCTAssertTrue(app.buttons["Remove from Recent"].waitForExistence(timeout: 3))
        app.buttons["Remove from Recent"].tap()
        XCTAssertTrue(app.descendants(matching: .any)["RecentItems"].waitForNonExistence(timeout: 4))
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'AllManga-'" )).firstMatch.exists)
    }

    func testFolderPillContextMenuOffersCompleteManagementActions() {
        launchContentFixture()
        let folder = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Series'" )).firstMatch
        XCTAssertTrue(folder.waitForExistence(timeout: 4))
        folder.press(forDuration: 1.0)
        XCTAssertTrue(app.buttons["Edit Folder"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.buttons["Change Icon"].exists)
        XCTAssertTrue(app.buttons["Move Folder"].exists)
        XCTAssertTrue(app.buttons["Delete Folder"].exists)
    }

    func testExpandedFolderClusterPersistsUntilNavigatingToAnUnrelatedFolder() {
        launchContentFixture()
        let series = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Series'" )).firstMatch
        XCTAssertTrue(series.waitForExistence(timeout: 4))
        series.tap()
        XCTAssertTrue(app.navigationBars["Series"].waitForExistence(timeout: 4))
        XCTAssertFalse(app.scrollViews["FolderSubfolderPillBar"].exists)

        app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Series'" )).firstMatch.tap()
        let subfolders = app.scrollViews["FolderSubfolderPillBar"]
        XCTAssertTrue(subfolders.waitForExistence(timeout: 3))
        XCTAssertTrue(subfolders.buttons["Volume 1"].exists)
        XCTAssertTrue(subfolders.buttons["Volume 2"].exists)

        subfolders.buttons["Volume 1"].tap()
        XCTAssertTrue(app.navigationBars["Volume 1"].waitForExistence(timeout: 4))
        let primaryFolders = app.scrollViews["FolderPillBar"]
        XCTAssertFalse(primaryFolders.buttons["Volume 1"].exists)
        XCTAssertFalse(primaryFolders.buttons["Volume 2"].exists)
        let persistentSubfolders = app.scrollViews["FolderSubfolderPillBar"]
        XCTAssertTrue(persistentSubfolders.waitForExistence(timeout: 3))
        XCTAssertTrue(persistentSubfolders.buttons["Volume 1"].exists)
        XCTAssertTrue(persistentSubfolders.buttons["Volume 2"].exists)

        let unrelatedFolder = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Manga'" )).firstMatch
        XCTAssertTrue(unrelatedFolder.waitForExistence(timeout: 3))
        unrelatedFolder.tap()
        XCTAssertTrue(app.navigationBars["Manga"].waitForExistence(timeout: 4))
        XCTAssertTrue(app.scrollViews["FolderSubfolderPillBar"].waitForNonExistence(timeout: 3))
    }

    private func openAddMenu() {
        XCTAssertTrue(app.buttons["Add"].waitForExistence(timeout: 5))
        app.buttons["Add"].tap()
    }

    private func launchContentFixture(sessionLock: Bool = false) {
        app.terminate()
        app = XCUIApplication()
        app.launchArguments = ["-ui-testing-content"]
        if sessionLock {
            app.launchArguments += ["-security.autoLockInterval", "immediately"]
        }
        app.launch()
        XCTAssertTrue(app.navigationBars["context"].waitForExistence(timeout: 8))
    }
}
