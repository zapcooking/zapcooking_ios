import XCTest

/// The logout question says that saved messages are deleted (#311), and all of it can be read at
/// the largest text size. Screenshots go to `docs/screenshots/accounts/`.
final class LogoutQuestionUITests: XCTestCase {
    private let sentence = "This account\u{2019}s private and group messages will be deleted from this device, and some may not come back."

    override func setUp() { continueAfterFailure = false }

    private func shoot(_ name: String) {
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }

    private func ask(_ scenario: String, _ arguments: [String] = []) -> (app: XCUIApplication, text: XCUIElement) {
        let app = XCUIApplication()
        app.launchArguments = ["-LogoutQuestionHarness", scenario] + arguments
        app.launch()
        let row = app.buttons["Logout"].firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 15), app.debugDescription)
        for _ in 0..<10 where !row.isHittable { app.swipeUp() }
        row.tap()
        let text = app.alerts.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", sentence)).firstMatch
        XCTAssertTrue(text.waitForExistence(timeout: 5), app.debugDescription)
        return (app, text)
    }

    private func finish(_ app: XCUIApplication) {
        app.alerts.buttons["Logout"].tap()
        XCTAssertTrue(app.staticTexts["Removed"].waitForExistence(timeout: 5))
    }

    func testEachAccountIsToldThatItsMessagesAreDeleted() {
        for scenario in ["wallet", "key", "signer"] {
            let (app, text) = ask(scenario)
            XCTAssertEqual(text.label.contains("Back up your wallet recovery phrase."), scenario == "wallet")
            shoot("logout-question-\(scenario)")
            finish(app)
        }
    }

    func testLargestText_canBeReadToTheEnd() {
        let (app, text) = ask("wallet", [
            "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL",
        ])
        shoot("logout-question-largest-text-top")
        let alert = app.alerts.firstMatch
        for _ in 0..<12 where text.frame.maxY > alert.buttons["Logout"].frame.minY {
            let from = alert.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.45))
            from.press(forDuration: 0.05, thenDragTo: alert.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.15)))
        }
        shoot("logout-question-largest-text-end")
        XCTAssertTrue(alert.buttons["Logout"].isHittable)
        finish(app)
    }

    // MARK: - Meal plan changes that aren't saved (#332)

    private func element(_ app: XCUIApplication, _ id: String) -> XCUIElement {
        app.descendants(matching: .any)[id].firstMatch
    }

    private func askUnsaved(_ scenario: String, _ arguments: [String] = [], launch: Bool = true, app: XCUIApplication = XCUIApplication()) -> XCUIApplication {
        if launch {
            app.launchArguments = ["-LogoutQuestionHarness", scenario] + arguments
            app.launch()
        }
        let row = app.buttons["Logout"].firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 15), app.debugDescription)
        for _ in 0..<10 where !row.isHittable { app.swipeUp() }
        row.tap()
        XCTAssertTrue(element(app, "unsaved-logout-text").waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertFalse(app.alerts.firstMatch.exists)
        XCTAssertTrue(element(app, "unsaved-logout-reminders").label.contains("private key"))
        return app
    }

    private func says(_ app: XCUIApplication, _ text: String, file: StaticString = #filePath, line: UInt = #line) {
        let match = app.staticTexts.containing(NSPredicate(format: "label BEGINSWITH %@", text)).firstMatch
        XCTAssertTrue(match.waitForExistence(timeout: 10), app.debugDescription, file: file, line: line)
    }

    func testUnsaved_stay_thenSaveAndSignOut() {
        for look in ["light", "dark"] {
            let app = askUnsaved("unsaved", ["-wisp_settings_color_scheme", look])
            says(app, "Some changes to your meal plan aren")
            shoot("logout-unsaved-\(look)")
            element(app, "unsaved-logout-stay").tap()
            XCTAssertTrue(element(app, "unsaved-logout-text").waitForNonExistence(timeout: 5))
            XCTAssertFalse(app.staticTexts["Removed"].exists)
            _ = askUnsaved("unsaved", launch: false, app: app)
            element(app, "unsaved-logout-save").tap()
            says(app, "Saving")
            shoot("logout-unsaved-saving-\(look)")
            XCTAssertTrue(app.staticTexts["Removed, saved"].waitForExistence(timeout: 10))
        }
    }

    func testUnsavedFails_thenDelete() {
        let app = askUnsaved("unsavedFails")
        element(app, "unsaved-logout-save").tap()
        says(app, "Some changes to your meal plan still aren")
        XCTAssertEqual(element(app, "unsaved-logout-save").label, "Try again")
        shoot("logout-unsaved-failed")
        let leave = element(app, "unsaved-logout-leave")
        XCTAssertLessThan(leave.frame.maxY, app.frame.maxY, "every choice is on screen without scrolling")
        expectation(for: NSPredicate(format: "isEnabled == true"), evaluatedWith: leave)
        waitForExpectations(timeout: 5)
        leave.tap()
        XCTAssertTrue(app.staticTexts["Removed"].waitForExistence(timeout: 5))
    }

    func testUnopened() {
        let app = askUnsaved("unopened")
        says(app, "Some unsaved changes on this device couldn")
        XCTAssertFalse(element(app, "unsaved-logout-save").exists)
        shoot("logout-unsaved-unopened")
        app.swipeDown(velocity: .fast)
        XCTAssertFalse(app.staticTexts["Removed"].exists)
    }

    func testUnsaved_largestText() {
        let app = askUnsaved("unsaved", ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"])
        shoot("logout-unsaved-largest-text-top")
        XCTAssertGreaterThan(element(app, "unsaved-logout-text").frame.height, 100, "the text grows too, not only the buttons")
        let save = element(app, "unsaved-logout-save"), leave = element(app, "unsaved-logout-leave")
        // Inside the sheet. On iPad that is only the middle half of the screen.
        func drag(_ from: CGFloat, _ to: CGFloat) {
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: from))
                .press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: to)))
        }
        for _ in 0..<20 where !leave.isHittable { drag(0.68, 0.35) }
        shoot("logout-unsaved-largest-text-end")
        XCTAssertTrue(leave.isHittable)
        for _ in 0..<20 where !save.isHittable { drag(0.5, 0.6) }
        save.tap()
        XCTAssertTrue(app.staticTexts["Removed, saved"].waitForExistence(timeout: 10))
    }
}
