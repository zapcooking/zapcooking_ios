import XCTest

/// VoiceOver has to say what each button under a post does. Two real cards in the
/// `-ZapGatingHarness`: the first has no counts, the second has 2 replies, 3 likes and 1 repost.
/// No login, and nothing is signed or sent.
final class PostButtonNamesUITests: XCTestCase {
    func testEveryButtonSaysWhatItDoes() {
        continueAfterFailure = true
        let app = XCUIApplication()
        app.launchArguments = ["-ZapGatingHarness"]
        app.launch()
        XCTAssertTrue(app.buttons["Reply"].firstMatch.waitForExistence(timeout: 30), app.debugDescription)

        for name in ["Reply", "Like", "Repost", "Zap", "Add to List", "Show details", "More options"] {
            XCTAssertTrue(app.buttons[name].firstMatch.exists, "no button says \(name)")
        }
        XCTAssertFalse(app.buttons["Like"].firstMatch.isSelected)

        for _ in 0..<5 where !app.buttons["Like, 3"].firstMatch.exists { app.swipeUp(velocity: .slow) }
        for name in ["Reply, 2", "Like, 3", "Repost, 1"] {
            XCTAssertTrue(app.buttons[name].firstMatch.exists, "no button says \(name)")
        }
        for bare in ["0", "1", "2", "3"] {
            XCTAssertFalse(app.buttons[bare].exists, "a button only says \(bare)")
        }

        app.buttons["Show details"].firstMatch.tap()
        XCTAssertTrue(app.buttons["Hide details"].firstMatch.waitForExistence(timeout: 5))
        app.terminate()
    }
}
