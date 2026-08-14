import XCTest

final class VaultPresentationUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUpWithError() throws {
        continueAfterFailure = false
        app = XCUIApplication()
        app.launchArguments = ["-ui-testing"]
        app.launch()
        XCTAssertTrue(app.navigationBars["Context"].waitForExistence(timeout: 8))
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

    func testSaveLinkPresentsDialog() {
        openAddMenu()
        app.buttons["Save Link"].tap()
        XCTAssertTrue(app.alerts["Save Link"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.alerts["Save Link"].textFields.firstMatch.exists)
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

    func testSavedSMBMountAppearsAsNetworkFolderAndOffersRefresh() {
        app.terminate()
        app = XCUIApplication()
        app.launchArguments = ["-ui-testing"]
        app.launchEnvironment["UI_TEST_SMB_MOUNT"] = "1"
        app.launch()
        XCTAssertTrue(app.navigationBars["Context"].waitForExistence(timeout: 8))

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
        XCTAssertTrue(app.buttons["Edit"].exists)
        XCTAssertFalse(app.buttons["Edit"].isEnabled)
    }

    func testFiveQueuedSharePhotosAppearInInputWithoutRestart() {
        app.terminate()
        app = XCUIApplication()
        app.launchArguments = ["-ui-testing-content"]
        app.launchEnvironment["UI_TEST_SHARED_INBOX_COUNT"] = "5"
        app.launch()

        XCTAssertTrue(app.navigationBars["Context"].waitForExistence(timeout: 8))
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

    func testFolderPillNavigatesAfterLibraryIsScrolled() {
        app.terminate()
        app = XCUIApplication()
        app.launchArguments = ["-ui-testing-content"]
        app.launchEnvironment["UI_TEST_SCROLL_GRID_COUNT"] = "18"
        app.launch()
        XCTAssertTrue(app.navigationBars["Context"].waitForExistence(timeout: 8))

        let pillBar = app.scrollViews["FolderPillBar"]
        let series = pillBar.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Series'" )).firstMatch
        XCTAssertTrue(series.waitForExistence(timeout: 4))

        app.swipeUp()
        app.swipeUp()
        // Re-query after scrolling so XCTest does not reuse the element frame
        // captured before the library changed its vertical offset.
        let scrolledSeries = app.scrollViews["FolderPillBar"].buttons
            .matching(NSPredicate(format: "label BEGINSWITH 'Series'" ))
            .firstMatch
        XCTAssertTrue(scrolledSeries.waitForExistence(timeout: 4))
        scrolledSeries.tap()

        XCTAssertTrue(
            app.navigationBars["Series"].waitForExistence(timeout: 4),
            "Releasing a folder pill after scrolling must run its navigation action."
        )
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

    func testBackgroundingPreservesOpenViewerAndUnlockedNavigationState() {
        launchContentFixture()
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Series'")).firstMatch.tap()
        let media = app.buttons.matching(NSPredicate(format: "label CONTAINS 'Page 1'")).firstMatch
        XCTAssertTrue(media.waitForExistence(timeout: 4))
        media.tap()
        XCTAssertTrue(app.buttons["Close Viewer"].waitForExistence(timeout: 5))

        XCUIDevice.shared.press(.home)
        app.activate()

        let unlockMatches = app.buttons.matching(identifier: "Unlock Session")
        let unlockSession = unlockMatches.element(boundBy: max(0, unlockMatches.count - 1))
        XCTAssertTrue(unlockSession.waitForExistence(timeout: 5), "Returning to an unlocked session must require reauthentication.")
        unlockSession.tap()
        XCTAssertTrue(app.buttons["Close Viewer"].waitForExistence(timeout: 5), "Returning from another app must preserve the active viewer instead of relocking and rebuilding navigation.")
    }

    func testFileContextMenuShowsMetadataAndDistinctActions() {
        launchContentFixture()
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Series'")).firstMatch.tap()
        let media = app.buttons.matching(NSPredicate(format: "label CONTAINS 'Page 1'")).firstMatch
        XCTAssertTrue(media.waitForExistence(timeout: 4))
        media.press(forDuration: 1.0)
        XCTAssertTrue(app.buttons["Open"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.buttons["Share"].exists)
        XCTAssertTrue(app.buttons["Details"].exists)
        XCTAssertTrue(app.buttons["Download Original"].exists)
        XCTAssertTrue(app.buttons["Move to Folder"].exists)
        XCTAssertTrue(app.buttons["Move to Trash"].exists)
        XCTAssertTrue(app.staticTexts["Page 1.jpg"].exists)
    }

    func testSelectionTrashOnlyConfirmsSelectedItems() {
        launchContentFixture()
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Series'")).firstMatch.tap()
        app.buttons["Edit"].tap()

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
        app.buttons["Edit"].tap()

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
        XCTAssertTrue(app.navigationBars["Context"].waitForExistence(timeout: 8))

        app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Series'")).firstMatch.tap()
        app.buttons["Edit"].tap()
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
        app.buttons["Edit"].tap()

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

        XCTAssertTrue(app.navigationBars["Context"].waitForExistence(timeout: 8))
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Series'")).firstMatch.tap()
        app.buttons["Edit"].tap()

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

    func testDraggingLastSelectedItemMovesTheWholeSelectionToFolderPill() {
        launchContentFixture()
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Series'")).firstMatch.tap()
        app.buttons["Edit"].tap()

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

        XCTAssertTrue(app.buttons["Edit"].waitForExistence(timeout: 4), "A successful batch drop should leave selection mode.")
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

        XCTAssertTrue(app.navigationBars["Context"].waitForExistence(timeout: 8))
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
        app.buttons["Edit"].tap()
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
        app.buttons["Edit"].tap()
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
        app.buttons["Edit"].tap()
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

    func testNativeMangaReaderUsesFloatingControlsAndPageNavigation() {
        app.terminate()
        app = XCUIApplication()
        app.launchArguments = ["-ui-testing-content"]
        app.launchEnvironment["UI_TEST_RECENT_LIBRARY"] = "1"
        app.launch()
        XCTAssertTrue(app.navigationBars["Context"].waitForExistence(timeout: 8))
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
        XCTAssertTrue(app.staticTexts["MangaLibrarySummary"].exists)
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
        XCTAssertTrue(app.scrollViews["RecentItems"].waitForExistence(timeout: 4))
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
        app.buttons["Edit"].tap()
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
        XCTAssertTrue(app.navigationBars["Context"].waitForExistence(timeout: 8))
        app.buttons["Favorites"].tap()
        XCTAssertTrue(app.staticTexts["Folders"].waitForExistence(timeout: 4))
        XCTAssertTrue(app.staticTexts["Items"].exists)
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label CONTAINS 'UI Manga'")).firstMatch.exists)
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label CONTAINS 'Page 1'")).firstMatch.exists)
    }

    func testAllDashboardShowsMangaInlineWithAllItems() {
        app.terminate()
        app = XCUIApplication()
        app.launchArguments = ["-ui-testing-content"]
        app.launchEnvironment["UI_TEST_RECENT_LIBRARY"] = "1"
        app.launch()
        XCTAssertTrue(app.navigationBars["Context"].waitForExistence(timeout: 8))
        XCTAssertTrue(app.scrollViews["RecentItems"].waitForExistence(timeout: 4))
        XCTAssertFalse(app.staticTexts["Recent"].exists)
        XCTAssertFalse(app.staticTexts["All Items"].exists)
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
        XCTAssertTrue(app.scrollViews["RecentItems"].waitForExistence(timeout: 8))

        let manga = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'RecentManga-'")).firstMatch
        let file = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'RecentEntry-'")).firstMatch
        XCTAssertTrue(manga.waitForExistence(timeout: 4))
        XCTAssertTrue(file.waitForExistence(timeout: 4))
        XCTAssertEqual(manga.frame.width, file.frame.width, accuracy: 0.5)
        XCTAssertEqual(manga.frame.height, file.frame.height, accuracy: 0.5)

        let allManga = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'AllManga-'" )).firstMatch
        XCTAssertTrue(allManga.waitForExistence(timeout: 4))
        XCTAssertEqual(manga.frame.width, allManga.frame.width, accuracy: 0.5)
        XCTAssertEqual(manga.frame.height, allManga.frame.height, accuracy: 0.5)
    }

    func testRecentMangaCanBeRemovedWithoutRemovingItFromAll() {
        app.terminate()
        app = XCUIApplication()
        app.launchArguments = ["-ui-testing-content"]
        app.launchEnvironment["UI_TEST_RECENT_LIBRARY"] = "1"
        app.launch()
        XCTAssertTrue(app.scrollViews["RecentItems"].waitForExistence(timeout: 8))
        let manga = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'RecentManga-'")).firstMatch
        XCTAssertTrue(manga.waitForExistence(timeout: 4))
        manga.press(forDuration: 1.0)
        XCTAssertTrue(app.buttons["Remove from Recent"].waitForExistence(timeout: 3))
        app.buttons["Remove from Recent"].tap()
        XCTAssertTrue(app.scrollViews["RecentItems"].waitForNonExistence(timeout: 4))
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

    private func launchContentFixture() {
        app.terminate()
        app = XCUIApplication()
        app.launchArguments = ["-ui-testing-content"]
        app.launch()
        XCTAssertTrue(app.navigationBars["Context"].waitForExistence(timeout: 8))
    }
}
