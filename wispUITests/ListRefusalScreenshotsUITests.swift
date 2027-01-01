import XCTest

/// The message a member gets when a change to a list isn't made, in light and dark.
///
/// Launches into `-ListRefusalHarness` (DEBUG): the real list screen with a list whose private
/// part can't be read. Screenshots are kept for export to `docs/screenshots/lists/`.
final class ListRefusalScreenshotsUITests: XCTestCase {

    override func setUp() {
        continueAfterFailure = false
    }

    override func tearDown() {
        XCUIDevice.shared.appearance = .light
    }

    func testMakingAnEntryPrivateIsRefused() { check(largestText: false) }
    func testLargestText() { check(largestText: true) }

    private func check(largestText: Bool) {
        for (name, appearance) in [("light", XCUIDevice.Appearance.light), ("dark", .dark)] {
            XCUIDevice.shared.appearance = appearance
            let app = XCUIApplication()
            // The app has its own light and dark setting, and starts dark.
            app.launchArguments = ["-ListRefusalHarness", "-wisp_settings_color_scheme", name]
            if largestText {
                app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
            }
            app.launch()
            let lock = app.buttons["list-member-privacy"]
            XCTAssertTrue(lock.waitForExistence(timeout: 20), "list not found:\n\(app.debugDescription)")
            XCTAssertEqual(lock.label, "Public")
            lock.tap()
            let alert = app.alerts["List not changed"]
            XCTAssertTrue(alert.waitForExistence(timeout: 5), "no message:\n\(app.debugDescription)")

            let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            shot.name = "list-not-changed\(largestText ? "-largest-text" : "")-\(name)"
            shot.lifetime = .keepAlways
            add(shot)

            alert.buttons["OK"].tap()
            XCTAssertTrue(alert.waitForNonExistence(timeout: 5), "the message stays")
            XCTAssertEqual(lock.label, "Public", "the entry was changed")
            app.terminate()
        }
    }
}
