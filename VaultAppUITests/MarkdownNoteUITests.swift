import XCTest

final class MarkdownNoteUITests: XCTestCase {
    func testHomeShowsMarkdownNotePreview() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-ui-testing-content"]
        app.launchEnvironment["UI_TEST_MARKDOWN"] = "# Weekend plans\nVisit the botanical gardens and bring a camera."
        app.launch()
        XCTAssertTrue(app.navigationBars["context"].waitForExistence(timeout: 10))
        let preview = app.buttons.matching(NSPredicate(format: "label CONTAINS 'Visit the botanical gardens'")).firstMatch
        XCTAssertTrue(preview.waitForExistence(timeout: 8))
        keep(app.screenshot(), "home-note-preview")
        app.buttons["Storage options"].tap()
        app.buttons["List"].tap()
        XCTAssertTrue(preview.waitForExistence(timeout: 5))
        keep(app.screenshot(), "home-note-list-preview")
    }

    func testMarkdownNoteCreateSaveAndRead() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-ui-testing-content"]
        app.launch()
        XCTAssertTrue(app.navigationBars["context"].waitForExistence(timeout: 10))

        let addButton = app.buttons["Add"].firstMatch
        XCTAssertTrue(addButton.waitForExistence(timeout: 5))
        addButton.tap()
        let newMenu = app.buttons["New"].firstMatch
        if newMenu.waitForExistence(timeout: 3) { newMenu.tap() }
        let note = app.buttons["Note"].firstMatch
        XCTAssertTrue(note.waitForExistence(timeout: 5))
        note.tap()

        let title = app.textFields.firstMatch
        XCTAssertTrue(title.waitForExistence(timeout: 5))
        title.typeText("Glass Markdown")
        let body = app.textViews.firstMatch
        body.tap()
        XCTAssertTrue(app.buttons["Bold"].waitForExistence(timeout: 4))
        keep(app.screenshot(), "edit")
        body.typeText("## Plan\nSome **bold** and `code` text.\n\n- [ ] first task\n- [x] done task\n\n> [!TIP]\n> Notes render natively.\n\n| A | B |\n|---|--:|\n| 1 | 2 |\n\n```swift\nlet x = 1\n```\n")
        app.buttons["Preview"].tap()
        XCTAssertTrue(app.staticTexts["Plan"].waitForExistence(timeout: 4))
        keep(app.screenshot(), "preview")
        app.buttons["Save"].tap()

        let saved = app.buttons.matching(NSPredicate(format: "label CONTAINS 'Glass Markdown'")).firstMatch
        XCTAssertTrue(saved.waitForExistence(timeout: 8))
        XCTAssertTrue(saved.label.contains("Some bold and code text."))
        keep(app.screenshot(), "home-secure-note-preview")
        saved.tap()
        XCTAssertTrue(app.staticTexts["Plan"].waitForExistence(timeout: 6))
        XCTAssertTrue(app.buttons["Edit"].exists)
        keep(app.screenshot(), "read")
    }

    func testImportedMarkdownFileOpensInReader() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-ui-testing-content"]
        app.launchEnvironment["UI_TEST_MARKDOWN"] = """
        # Japan — Places to Visit
        Compiled from Instagram saves.

        ## Tokyo — Shopping
        - **White tee concept store (Sendagaya)** — A whole shop for the perfect tee. (https://www.instagram.com/reel/DdgXjnIRG3Q/)
          - Image: https://archive-list.com/assets/photos/lg/fffffft-sendagaya---------tokyo.jpg
        - **Solakzade (Omotesando)** — Appointment-only vintage eyewear.
        """
        app.launch()
        XCTAssertTrue(app.navigationBars["context"].waitForExistence(timeout: 10))
        let file = app.buttons.matching(NSPredicate(format: "label CONTAINS 'Japan — Places to Visit'")).firstMatch
        XCTAssertTrue(file.waitForExistence(timeout: 8))
        file.tap()
        XCTAssertTrue(app.staticTexts["Japan — Places to Visit"].waitForExistence(timeout: 6))
        XCTAssertFalse(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH '# Japan'")).firstMatch.exists)
        sleep(4)
        keep(app.screenshot(), "markdown-file")
        app.buttons["Edit"].tap()
        let editor = app.textViews.firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 4))
        sleep(1)
        editor.typeText("\n\n**Saved edit marker**\n\n")
        keep(app.screenshot(), "markdown-file-edit")
        app.buttons["Save"].tap()
        XCTAssertTrue(file.waitForExistence(timeout: 8))
        file.tap()
        XCTAssertTrue(app.staticTexts["Saved edit marker"].waitForExistence(timeout: 6))
        keep(app.screenshot(), "markdown-file-reopened")
        app.navigationBars.buttons.element(boundBy: 0).tap()
        let recent = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'RecentEntry-' OR identifier == 'RecentItems'")).firstMatch
        XCTAssertTrue(recent.waitForExistence(timeout: 6))
        let titled = app.buttons.matching(NSPredicate(format: "label CONTAINS 'Japan — Places to Visit'")).firstMatch
        XCTAssertTrue(titled.waitForExistence(timeout: 6))
        keep(app.screenshot(), "home-after-markdown")
    }

    private func keep(_ screenshot: XCUIScreenshot, _ name: String) {
        let attachment = XCTAttachment(screenshot: screenshot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
