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
}
