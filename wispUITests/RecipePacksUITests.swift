import XCTest

/// Spec section 9, screens (U1 to U3), and the PR's screenshots. Runs the real
/// Recipes tab in `-RecipePacksHarness`.
final class RecipePacksUITests: XCTestCase {

    override func setUp() { continueAfterFailure = false }

    private static let largest = [
        "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL",
    ]

    @MainActor
    private func launch(_ scenario: String, _ extra: [String] = [], packs: Bool = true) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-RecipePacksHarness", scenario] + extra
        app.launch()
        if packs {
            XCTAssertTrue(app.buttons["recipes-section-packs"].waitForExistence(timeout: 20))
            app.buttons["recipes-section-packs"].tap()
        }
        return app
    }

    @MainActor
    private func shoot(_ name: String) {
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }

    private func pack(_ app: XCUIApplication, _ id: String) -> XCUIElement { app.buttons["recipe-pack-\(id)"] }

    @MainActor
    func testFlagOffChangesNothing() {
        let app = launch("off", packs: false)
        XCTAssertTrue(app.buttons["More categories"].waitForExistence(timeout: 20))
        XCTAssertFalse(app.buttons["recipes-section-packs"].exists)
        XCTAssertEqual(app.staticTexts["harness-requests"].label, "requests 0")
    }

    @MainActor
    func testRecipeScrollPositionIsKept() {
        let app = launch("packs", packs: false)
        let packs = app.buttons["recipes-section-packs"]
        XCTAssertTrue(packs.waitForExistence(timeout: 20))
        XCTAssertEqual(app.staticTexts["harness-requests"].label, "requests 0", "no request before Packs opens")
        app.swipeUp()
        app.swipeUp()
        // Wait for it to come to rest.
        let recipe = app.buttons.matching(NSPredicate(format: "label ENDSWITH ' 9' OR label ENDSWITH ' 11'")).firstMatch
        XCTAssertTrue(recipe.waitForExistence(timeout: 5))
        var before = recipe.frame
        for _ in 0..<20 {
            Thread.sleep(forTimeInterval: 0.3)
            if recipe.frame == before { break }
            before = recipe.frame
        }
        packs.tap()
        XCTAssertTrue(pack(app, "weeknight").waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["More categories"].exists, "the chips are for recipes")
        app.buttons["recipes-section-recipes"].tap()
        XCTAssertTrue(app.buttons["More categories"].waitForExistence(timeout: 5))
        XCTAssertTrue(recipe.isHittable)
        XCTAssertEqual(recipe.frame.minY, before.minY, accuracy: 2)
    }

    @MainActor
    func testDiscoverAndOpeningAPack() {
        let app = launch("packs")
        let card = pack(app, "weeknight")
        XCTAssertTrue(card.waitForExistence(timeout: 10))
        XCTAssertEqual(card.label, "Weeknight Dinners, Ann Baker, 6 recipes")
        shoot("discover")
        card.tap()
        let recipe = app.buttons["Shakshuka"]
        XCTAssertTrue(recipe.waitForExistence(timeout: 10))
        recipe.tap()
        XCTAssertTrue(app.staticTexts["opened-recipe"].waitForExistence(timeout: 5))
        XCTAssertEqual(app.staticTexts["opened-recipe"].label, "Opened dish-0")
    }

    @MainActor
    func testLightDiscover() {
        let app = launch("packs", ["-wisp_settings_color_scheme", "light"])
        XCTAssertTrue(pack(app, "weeknight").waitForExistence(timeout: 10))
        shoot("discover-light")
    }

    @MainActor
    func testPackWithMissingRecipes() {
        let app = launch("packs")
        XCTAssertTrue(pack(app, "picnic").waitForExistence(timeout: 10))
        if !pack(app, "picnic").isHittable { app.swipeUp() }
        pack(app, "picnic").tap()
        XCTAssertTrue(app.staticTexts["Couldn't load 1 recipe"].waitForExistence(timeout: 20))
        XCTAssertTrue(app.staticTexts["1 recipe couldn't be found."].exists)
        XCTAssertEqual(app.buttons.matching(identifier: "packs-try-again").count, 1)
        XCTAssertGreaterThanOrEqual(app.buttons["packs-try-again"].frame.height, 44)
        shoot("pack-missing-recipes")
        app.buttons["recipe-pack-menu"].tap()
        XCTAssertTrue(app.buttons["Report"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Mute User"].exists)
        shoot("pack-menu")
    }

    @MainActor
    func testReportAndMuteAreOnlyForOtherPeoplesPacks() {
        let app = launch("packs")
        XCTAssertTrue(pack(app, "weeknight").waitForExistence(timeout: 10))
        pack(app, "weeknight").press(forDuration: 1.2)
        XCTAssertTrue(app.buttons["Report"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Mute User"].exists)
        shoot("card-menu")
        // Close the menu.
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.97)).tap()
        app.buttons["packs-tab-mine"].tap()
        XCTAssertTrue(pack(app, "my-recipes").waitForExistence(timeout: 10))
        pack(app, "my-recipes").press(forDuration: 1.2)
        XCTAssertFalse(app.buttons["Report"].waitForExistence(timeout: 2))
        if !pack(app, "my-recipes").isHittable { app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.97)).tap() }
    }

    @MainActor
    func testSavedWithMissingPacks() {
        let app = launch("packs")
        app.buttons["packs-tab-saved"].tap()
        XCTAssertTrue(app.staticTexts["1 saved pack couldn't be loaded."].waitForExistence(timeout: 20))
        XCTAssertTrue(app.staticTexts["1 saved pack couldn't be found."].exists)
        XCTAssertTrue(pack(app, "weeknight").exists)
        XCTAssertEqual(app.buttons.matching(identifier: "packs-try-again").count, 1)
        shoot("saved-missing")
    }

    @MainActor
    func testNoPacks() {
        let app = launch("none")
        XCTAssertTrue(app.staticTexts["No recipe packs found"].waitForExistence(timeout: 10))
        shoot("none")
        app.buttons["packs-tab-mine"].tap()
        XCTAssertTrue(app.staticTexts["You have not published any packs"].waitForExistence(timeout: 10))
        app.buttons["packs-tab-saved"].tap()
        XCTAssertTrue(app.staticTexts["No saved packs yet. Packs you save on zap.cooking show up here."]
            .waitForExistence(timeout: 10))
    }

    @MainActor
    func testCouldNotLoad() {
        let app = launch("failed")
        let text = "Recipe packs couldn't be loaded. Check your connection and try again."
        for tab in ["discover", "mine", "saved"] {
            app.buttons["packs-tab-\(tab)"].tap()
            XCTAssertTrue(app.staticTexts[text].waitForExistence(timeout: 10))
            let retry = app.buttons["packs-try-again"]
            XCTAssertGreaterThanOrEqual(retry.frame.height, 44)
            XCTAssertGreaterThanOrEqual(retry.frame.width, 44)
        }
        shoot("failed")
    }

    @MainActor
    func testLargestText() {
        let app = launch("packs", Self.largest)
        let card = pack(app, "weeknight")
        XCTAssertTrue(card.waitForExistence(timeout: 10))
        XCTAssertEqual(card.label, "Weeknight Dinners, Ann Baker, 6 recipes")
        shoot("discover-largest-text")
        for id in ["recipes-section-recipes", "recipes-section-packs", "packs-tab-discover", "packs-tab-saved"] {
            XCTAssertGreaterThanOrEqual(app.buttons[id].frame.height, 44, id)
        }
        for _ in 0..<6 where !pack(app, "picnic").isHittable { app.swipeUp() }
        pack(app, "picnic").tap()
        XCTAssertTrue(app.staticTexts["Couldn't load 1 recipe"].waitForExistence(timeout: 20))
        shoot("pack-largest-text")
        app.swipeUp()
        shoot("pack-largest-text-recipes")
    }
}
