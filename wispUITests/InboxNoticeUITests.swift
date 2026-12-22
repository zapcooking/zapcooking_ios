import XCTest

/// The inbox card on Messages, and the PR's screenshots, in `-InboxNoticeHarness`.
final class InboxNoticeUITests: XCTestCase {

    override func setUp() { continueAfterFailure = false }

    @MainActor
    private func launch(_ scenario: String, _ extra: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-InboxNoticeHarness", scenario] + extra
        app.launch()
        XCTAssertTrue(app.buttons["Move my inbox"].waitForExistence(timeout: 20))
        return app
    }

    @MainActor
    private func shoot(_ name: String) {
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }

    @MainActor
    func testMove() {
        let app = launch("others", ["-wisp_settings_color_scheme", "light"])
        XCTAssertTrue(app.staticTexts["Your other inboxes stay as they are."].exists)
        shoot("inbox-others-light")
        app.buttons["Move my inbox"].tap()
        XCTAssertTrue(app.staticTexts["Moving your inbox…"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Your inbox has moved."].waitForExistence(timeout: 20))
        shoot("inbox-moved-light")
        app.buttons["Done"].tap()
        XCTAssertTrue(app.staticTexts["Your inbox has moved."].waitForNonExistence(timeout: 5))
    }

    @MainActor
    func testFailed() {
        let app = launch("failed", ["-wisp_settings_color_scheme", "dark"])
        app.buttons["Move my inbox"].tap()
        XCTAssertTrue(app.buttons["Try again"].waitForExistence(timeout: 20))
        shoot("inbox-failed-dark")
    }

    @MainActor
    func testLargestText() throws {
        let app = launch("only", [
            "-wisp_settings_color_scheme", "dark",
            "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL",
        ])
        shoot("inbox-largest-text")
        try reachesBothButtons(app)
    }

    @MainActor
    func testLargestTextInLandscape() throws {
        XCUIDevice.shared.orientation = .landscapeLeft
        defer { XCUIDevice.shared.orientation = .portrait }
        let app = launch("others", [
            "-wisp_settings_color_scheme", "light",
            "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL",
        ])
        shoot("inbox-largest-text-landscape-top")
        try reachesBothButtons(app, shot: "inbox-largest-text-landscape-buttons")
    }

    /// Scrolls to the end, where neither button may be under the compose button.
    @MainActor
    private func reachesBothButtons(_ app: XCUIApplication, shot: String? = nil) throws {
        let move = app.buttons["Move my inbox"], notNow = app.buttons["Not now"]
        let compose = app.buttons["New message"].frame
        for _ in 0..<12 where !(notNow.isHittable && notNow.frame.maxY <= compose.minY) {
            app.scrollViews.firstMatch.swipeUp(velocity: .slow)
        }
        if let shot { shoot(shot) }
        XCTAssertTrue(notNow.isHittable)
        for _ in 0..<4 where !move.isHittable { app.scrollViews.firstMatch.swipeDown(velocity: .slow) }
        XCTAssertTrue(move.isHittable)
        for _ in 0..<4 where !notNow.isHittable { app.scrollViews.firstMatch.swipeUp(velocity: .slow) }
        notNow.tap()
        XCTAssertTrue(move.waitForNonExistence(timeout: 5))
    }
}
