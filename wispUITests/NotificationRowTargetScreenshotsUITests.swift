import XCTest

/// What a reaction / repost row on my own recipe shows under itself, and
/// which reader a tap opens.
///
/// Launches into `-NotificationRowTargetHarness <scenario>` (DEBUG): the real
/// `NotificationRowView` in a `NavigationStack`, no login, no network. Each
/// destination in the harness is a label naming the route that was pushed.
/// Screenshots are kept in the result bundle (`.keepAlways`) for export to
/// `docs/screenshots/notifications/`.
final class NotificationRowTargetScreenshotsUITests: XCTestCase {

    override func setUp() {
        continueAfterFailure = false
    }

    private func launch(_ scenario: String) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-NotificationRowTargetHarness", scenario]
        app.launch()
        XCTAssertTrue(app.staticTexts["Amelia"].waitForExistence(timeout: 15),
                      "row not found:\n\(app.debugDescription)")
        return app
    }

    private func shoot(_ name: String) {
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }

    private func tapRecipeCard(_ app: XCUIApplication, shot: String) {
        let title = app.staticTexts["Weeknight Sourdough"]
        XCTAssertTrue(title.waitForExistence(timeout: 10),
                      "recipe card not under the row:\n\(app.debugDescription)")
        shoot(shot)
        title.tap()
    }

    private func assertOpenedRecipeReader(_ app: XCUIApplication) {
        let opened = app.staticTexts["opened-route"]
        XCTAssertTrue(opened.waitForExistence(timeout: 10), "nothing opened:\n\(app.debugDescription)")
        XCTAssertEqual(opened.label, "Opened recipe reader: harness-sourdough")
    }

    /// A repost that names my recipe's coordinate and no event id used to
    /// show nothing under the row. It shows the recipe and opens its reader.
    func testCoordinateOnlyRowShowsTheRecipeAndOpensItsReader() {
        let app = launch("coordinateOnly")
        tapRecipeCard(app, shot: "row-target-coordinate-only")
        assertOpenedRecipeReader(app)
        shoot("row-target-coordinate-only-opened")
    }

    /// A reaction that names my recipe's coordinate beside an event id that
    /// is someone else's note used to show that note. The id is ignored.
    func testCoordinateWinsOverAnUncheckedEventId() {
        let app = launch("coordinateWithForeignId")
        tapRecipeCard(app, shot: "row-target-coordinate-with-foreign-id")
        XCTAssertFalse(app.staticTexts["Stranger"].exists, "the unchecked e id was rendered")
        assertOpenedRecipeReader(app)
    }

    /// A reaction on my recipe by event id alone, the id being one of mine:
    /// the recipe reader, not a note thread. Unchanged by this PR.
    func testRecipeKnownOnlyByIdOpensTheRecipeReader() {
        let app = launch("recipeById")
        tapRecipeCard(app, shot: "row-target-recipe-by-id")
        assertOpenedRecipeReader(app)
        shoot("row-target-recipe-by-id-opened")
    }
}
