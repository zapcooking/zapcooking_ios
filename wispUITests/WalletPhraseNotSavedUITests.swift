import XCTest

/// When a wallet's phrase can't be saved, the setup screen says so and nothing changes (#318).
/// Screenshots go to `docs/screenshots/wallet/`.
final class WalletPhraseNotSavedUITests: XCTestCase {
    private let message = "Couldn't save this wallet on your phone, so nothing was changed."

    override func setUp() { continueAfterFailure = false }

    private func attach(_ name: String) {
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }

    func testCreateAndRestoreSayNothingWasChanged() {
        let app = XCUIApplication()
        app.launchArguments = ["-WalletPhraseHarness"]
        app.launch()

        let create = app.buttons.containing(.staticText, identifier: "Create new wallet").firstMatch
        XCTAssertTrue(create.waitForExistence(timeout: 15), app.debugDescription)
        create.tap()
        app.buttons["I've backed this up — continue"].tap()
        XCTAssertTrue(app.staticTexts[message].waitForExistence(timeout: 5), app.debugDescription)
        attach("wallet-phrase-not-saved-create")

        app.buttons["Back"].tap()
        XCTAssertTrue(create.waitForExistence(timeout: 5))
        XCTAssertFalse(app.staticTexts[message].exists, "the message stayed after going back")

        app.buttons.containing(.staticText, identifier: "Restore from seed phrase").firstMatch.tap()
        app.textViews.firstMatch.tap()
        app.textViews.firstMatch.typeText(Array(repeating: "abandon", count: 11).joined(separator: " ") + " about")
        app.buttons["Restore wallet"].tap()
        XCTAssertTrue(app.staticTexts[message].waitForExistence(timeout: 5), app.debugDescription)
        attach("wallet-phrase-not-saved-restore")
    }
}
