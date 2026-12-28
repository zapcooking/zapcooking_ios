import XCTest

/// Leaving a group whose relay can't be reached (#328). Screenshots go to `docs/screenshots/chat/`.
final class LeaveGroupUITests: XCTestCase {
    private let error = "Couldn't leave the group. You may still be a member. Couldn't reach the relay."

    override func setUp() { continueAfterFailure = false }

    private func open(_ look: String) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-LeaveGroupHarness", "-wisp_settings_color_scheme", look]
        app.launch()
        XCTAssertTrue(app.buttons["Leave group"].waitForExistence(timeout: 15), app.debugDescription)
        XCTAssertFalse(app.buttons["Remove from my list"].exists)
        return app
    }

    private func tryToLeave(_ app: XCUIApplication) {
        app.buttons["Leave group"].tap()
        let confirm = app.buttons["Leave"].firstMatch
        XCTAssertTrue(confirm.waitForExistence(timeout: 5), app.debugDescription)
        confirm.tap()
        XCTAssertTrue(app.staticTexts[error].waitForExistence(timeout: 15), app.debugDescription)
        // The harness redraws every second, with a new room model.
        sleep(3)
        XCTAssertTrue(app.staticTexts[error].exists)
        XCTAssertTrue(app.buttons["Remove from my list"].isHittable, app.debugDescription)
    }

    private func shoot(_ name: String) {
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }

    func testAfterAFailedLeave_theGroupCanBeRemoved() {
        for look in ["light", "dark"] {
            let app = open(look)
            tryToLeave(app)
            shoot("leave-group-failed-\(look)")
            app.buttons["Remove from my list"].tap()
            XCTAssertTrue(app.staticTexts["Removed"].waitForExistence(timeout: 10), app.debugDescription)
        }
    }

    func testComingBack_startsWithLeavingAgain() {
        let app = open("light")
        tryToLeave(app)
        // The back button, which has no name of its own.
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.085, dy: 0.105)).tap()
        XCTAssertTrue(app.buttons["Open Room info"].waitForExistence(timeout: 5), app.debugDescription)
        app.buttons["Open Room info"].tap()
        XCTAssertTrue(app.buttons["Leave group"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["Remove from my list"].exists)
        XCTAssertFalse(app.staticTexts[error].exists)
        tryToLeave(app)
        app.buttons["Remove from my list"].tap()
        XCTAssertTrue(app.staticTexts["Removed"].waitForExistence(timeout: 10))
    }
}
