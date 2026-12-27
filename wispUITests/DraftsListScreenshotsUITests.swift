import XCTest

/// Screenshot evidence for the Drafts tab: articles and recipes with their
/// badge and title, the message when one is tapped, and a poll that opens with
/// its options. Launches into `-ScheduledListHarness -DraftsHarness YES`
/// (DEBUG): the real `DraftsScheduledView` over drafts held in memory.
final class DraftsListScreenshotsUITests: XCTestCase {

    override func setUp() {
        continueAfterFailure = false
    }

    private func launch(_ extra: String...) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-ScheduledListHarness", "-DraftsHarness", "YES"] + extra
        app.launch()
        return app
    }

    private func attachScreen(_ name: String) {
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }

    func testArticlesAndRecipesHaveABadge_andDoNotOpen() {
        let app = launch()
        let title = app.staticTexts["Peposo alla fornacina"]
        XCTAssertTrue(title.waitForExistence(timeout: 15), app.debugDescription)
        XCTAssertTrue(app.staticTexts["RECIPE"].exists)
        XCTAssertTrue(app.staticTexts["ARTICLE"].exists)
        attachScreen("drafts-list-kinds")

        title.tap()
        XCTAssertTrue(app.alerts["Can't open this draft"].waitForExistence(timeout: 5), app.debugDescription)
        attachScreen("drafts-not-editable")
        app.alerts.buttons["OK"].tap()
        XCTAssertFalse(app.navigationBars["New Post"].exists)
    }

    func testEditsNoRelayHasYet_saySo() {
        let app = launch("-DraftsHarnessOffline", "YES")
        XCTAssertTrue(app.staticTexts["Peposo alla fornacina"].waitForExistence(timeout: 15), app.debugDescription)
        let labels = app.descendants(matching: .staticText).matching(NSPredicate(format: "label == 'Only on this phone so far'"))
        XCTAssertEqual(labels.count, 1)
        attachScreen("drafts-only-on-this-phone")
    }

    func testAPollOpensWithItsOptions() {
        let app = launch()
        let time = app.staticTexts["Peposo alla fornacina"]
        XCTAssertTrue(time.waitForExistence(timeout: 15), app.debugDescription)
        // The question is drawn by a text view that takes taps itself, so tap
        // beside the row's name instead.
        let question = app.descendants(matching: .any)
            .matching(NSPredicate(format: "value CONTAINS 'Brisket or ribs'")).firstMatch
        XCTAssertTrue(question.waitForExistence(timeout: 5), app.debugDescription)
        question.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0)).withOffset(CGVector(dx: 0, dy: -12)).tap()
        let option = app.textFields.matching(NSPredicate(format: "value == 'Brisket'")).firstMatch
        XCTAssertTrue(option.waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertTrue(app.textFields.matching(NSPredicate(format: "value == 'Ribs'")).firstMatch.exists)
        attachScreen("drafts-poll-reopened")
    }
}
