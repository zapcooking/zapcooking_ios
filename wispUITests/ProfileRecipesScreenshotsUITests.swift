import XCTest

/// The Recipes tab on a profile: first in the bar, Notes still where a
/// profile opens, the author's recipes in the poster grid, one short line
/// when there are none, and a card tap that opens the recipe reader.
///
/// Launches into `-ProfileRecipesHarness <scenario>` (DEBUG): the real
/// `ProfileView` in a `NavigationStack`, no login. Screenshots are kept in
/// the result bundle (`.keepAlways`) for export to `docs/screenshots/profile/`.
/// Run it on a small and a large phone — the bar holds eleven tabs.
final class ProfileRecipesScreenshotsUITests: XCTestCase {

    override func setUp() {
        continueAfterFailure = false
    }

    private func launch(_ scenario: String) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-ProfileRecipesHarness", scenario]
        app.launch()
        XCTAssertTrue(app.buttons["Recipes"].waitForExistence(timeout: 20),
                      "tab bar not found:\n\(app.debugDescription)")
        return app
    }

    private func shoot(_ name: String) {
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }

    /// Recipes leads the strip and Notes sits beside it; opening the profile
    /// did not land on Recipes, so no recipe card is on screen yet.
    private func assertOpensOnNotes(_ app: XCUIApplication) {
        let recipes = app.buttons["Recipes"]
        let notes = app.buttons["Notes"]
        XCTAssertTrue(notes.exists, "Notes tab missing")
        XCTAssertLessThan(recipes.frame.minX, notes.frame.minX, "Recipes is not first in the bar")
        XCTAssertFalse(app.staticTexts["Weeknight Sourdough"].exists,
                       "the profile opened on Recipes, not Notes")
    }

    private func openRecipesTab(_ app: XCUIApplication) {
        assertOpensOnNotes(app)
        app.buttons["Recipes"].tap()
    }

    private func assertGridAndOpenACard(_ app: XCUIApplication, shot: String) {
        let card = app.buttons["Weeknight Sourdough"]
        XCTAssertTrue(card.waitForExistence(timeout: 10),
                      "no recipe cards:\n\(app.debugDescription)")
        XCTAssertTrue(app.buttons["Tuscan Peposo"].exists)
        shoot(shot)
        card.tap()
        let opened = app.staticTexts["opened-route"]
        XCTAssertTrue(opened.waitForExistence(timeout: 10), "the card opened nothing")
        XCTAssertEqual(opened.label, "Opened recipe reader: weeknight-sourdough")
    }

    func testOwnProfileWithRecipes() {
        let app = launch("own")
        openRecipesTab(app)
        assertGridAndOpenACard(app, shot: "profile-recipes-own")
    }

    func testOtherProfileWithRecipes() {
        let app = launch("other")
        openRecipesTab(app)
        assertGridAndOpenACard(app, shot: "profile-recipes-other")
    }

    /// The empty line shows once the relay query for the made-up pubkey has
    /// come back with nothing, so allow for the query's 12 s ceiling.
    func testOwnProfileEmpty() {
        let app = launch("ownEmpty")
        openRecipesTab(app)
        XCTAssertTrue(app.staticTexts["You haven't published any recipes yet"].waitForExistence(timeout: 30),
                      "own empty line missing:\n\(app.debugDescription)")
        shoot("profile-recipes-own-empty")
    }

    func testOtherProfileEmpty() {
        let app = launch("otherEmpty")
        openRecipesTab(app)
        XCTAssertTrue(app.staticTexts["No recipes yet"].waitForExistence(timeout: 30),
                      "other empty line missing:\n\(app.debugDescription)")
        shoot("profile-recipes-other-empty")
    }
}
