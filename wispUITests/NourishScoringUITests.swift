import XCTest

/// Nourish scoring screens, and the PR's screenshots, in `-NourishScoringHarness`.
final class NourishScoringUITests: XCTestCase {

    override func setUp() { continueAfterFailure = false }

    @MainActor
    private func launch(_ scenario: String, _ extra: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-NourishScoringHarness", scenario] + extra
        app.launch()
        XCTAssertTrue(app.buttons["nourish-score"].waitForExistence(timeout: 20))
        return app
    }

    @MainActor
    private func shoot(_ name: String) {
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }

    private func text(_ app: XCUIApplication, _ text: String) -> XCUIElement {
        app.staticTexts.matching(NSPredicate(format: "label == %@", text)).firstMatch
    }

    @MainActor
    func testScore() {
        let app = launch("score", ["-wisp_settings_color_scheme", "light"])
        shoot("ready-light")
        app.buttons["nourish-score"].tap()
        XCTAssertTrue(text(app, "7/10").waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["nourish-score"].exists)
        shoot("card-light")
    }

    @MainActor
    func testScoring() {
        let app = launch("slow", ["-wisp_settings_color_scheme", "dark"])
        shoot("ready")
        app.buttons["nourish-score"].tap()
        XCTAssertTrue(text(app, "Scoring… (this can take a moment)").waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["nourish-score"].exists)
        shoot("scoring")
    }

    @MainActor
    func testConsent() {
        let app = launch("consent")
        app.buttons["nourish-score"].tap()
        XCTAssertTrue(app.buttons["Not now"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["Not now"].isHittable)
        shoot("consent")
        app.buttons["Not now"].tap()
        XCTAssertTrue(app.buttons["Not now"].waitForNonExistence(timeout: 10))
        XCTAssertTrue(app.buttons["nourish-score"].isEnabled)
        app.buttons["nourish-score"].tap()
        XCTAssertTrue(app.buttons["Allow"].waitForExistence(timeout: 10))
        app.buttons["Allow"].tap()
        XCTAssertTrue(text(app, "7/10").waitForExistence(timeout: 10))
    }

    @MainActor
    func testNotAMember() {
        let app = launch("member")
        app.buttons["nourish-score"].tap()
        XCTAssertTrue(text(app, "Nourish scoring is a Cook+ members feature.").waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["cook-plus-membership-link"].exists)
        shoot("members")
    }

    @MainActor
    func testProblems() {
        for (scenario, message) in [
            ("unavailable", "Nourish scoring isn't available right now. Try again in a bit."),
            ("unsigned", "That didn't go through because it wasn't signed. Try again when you're ready."),
            ("failed", "We couldn't score this recipe. Check your connection and try again."),
        ] {
            let app = launch(scenario)
            app.buttons["nourish-score"].tap()
            XCTAssertTrue(text(app, message).waitForExistence(timeout: 10))
            XCTAssertTrue(app.buttons["nourish-retry"].isHittable)
            shoot(scenario)
            app.terminate()
        }
    }
}
