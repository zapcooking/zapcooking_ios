import XCTest

/// Plan with Cheffy on the planner, in `-PlannerHarness <scenario> -CheffyHarness
/// <answer>` (DEBUG): the real planner, sheet and save, with made-up recipes and answers.
///
/// Screenshots are kept in the result bundle for `docs/screenshots/planner/`. Run on an
/// iPhone and an iPad.
final class CheffyPlanUITests: XCTestCase {

    override func setUp() { continueAfterFailure = false }

    private func launch(_ scenario: String, _ answer: String?, light: Bool = false, largest: Bool = false) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-PlannerHarness", scenario, "-wisp_settings_color_scheme", light ? "light" : "dark"]
        if let answer { app.launchArguments += ["-CheffyHarness", answer] }
        if largest {
            app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        }
        app.launch()
        XCTAssertTrue(element(app, "planner-week").waitForExistence(timeout: 30), app.debugDescription)
        return app
    }

    private func element(_ app: XCUIApplication, _ id: String) -> XCUIElement {
        app.descendants(matching: .any)[id].firstMatch
    }

    private func appears(_ element: XCUIElement, _ timeout: TimeInterval = 10, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(element.waitForExistence(timeout: timeout), file: file, line: line)
    }

    private func shoot(_ name: String) {
        sleep(1)
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }

    private func openForm(_ app: XCUIApplication, _ button: String = "planner-cheffy") {
        let open = element(app, button)
        appears(open)
        open.tap()
        appears(element(app, "cheffy-minutes"))
    }

    private func submit(_ app: XCUIApplication) {
        let submit = element(app, "cheffy-submit")
        scroll(app, to: submit)
        submit.tap()
    }

    private func scroll(_ app: XCUIApplication, to element: XCUIElement) {
        // Between the title and the button at the bottom, which cover what's behind them.
        // Small steps, because a swipe can go right past it on iPad's short sheet.
        let submit = self.element(app, "cheffy-submit"), isSubmit = element.identifier == "cheffy-submit"
        let middle = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        for _ in 0..<60 {
            let top = app.navigationBars.firstMatch.frame.maxY
            let bottom = isSubmit || !submit.exists ? app.frame.maxY : submit.frame.minY
            let isAbove = element.frame.minY < top + 4
            if element.isHittable, !isAbove, element.frame.maxY < bottom { return }
            middle.press(forDuration: 0.05, thenDragTo: middle.withOffset(CGVector(dx: 0, dy: isAbove ? 150 : -150)),
                         withVelocity: .slow, thenHoldForDuration: 0.2)
        }
        XCTFail("Not in view: \(element)")
    }

    /// C3, C5
    func testNoButton_withoutTheFlagOrAWeekThatCanBeEdited() {
        for (scenario, answer) in [("week", nil), ("notConfirmedPlan", "plan"), ("readOnly", "plan"), ("locked", "plan")] as [(String, String?)] {
            let app = launch(scenario, answer)
            sleep(2)
            XCTAssertFalse(element(app, "planner-cheffy").exists, scenario)
            XCTAssertFalse(element(app, "planner-cheffy-empty").exists, scenario)
        }
    }

    /// C23, C31, C33: the whole way, from the empty week to meals on the planner.
    func testPlanAndAdd() {
        for light in [false, true] {
            let look = light ? "light" : "dark"
            let app = launch("empty", "plan", light: light)
            appears(element(app, "planner-cheffy-empty"))
            shoot("cheffy-empty-week-\(look)")
            openForm(app, "planner-cheffy-empty")
            shoot("cheffy-form-\(look)")
            submit(app)
            let first = element(app, "cheffy-view-mon-dinner")
            appears(first)
            shoot("cheffy-preview-\(look)")
            XCTAssertTrue(first.label.hasPrefix("View Monday dinner, "), first.label)
            XCTAssertTrue(element(app, "cheffy-remove-mon-dinner").label.hasPrefix("Remove Monday dinner, "))

            app.navigationBars.firstMatch.swipeDown(velocity: .fast)
            sleep(1)
            XCTAssertTrue(element(app, "cheffy-add").exists, "a swipe closed the preview")

            element(app, "cheffy-remove-mon-dinner").tap()
            XCTAssertTrue(first.waitForNonExistence(timeout: 5))
            element(app, "cheffy-add").tap()
            let tuesday = element(app, "planner-tue-dinner")
            appears(tuesday)
            XCTAssertFalse(tuesday.label.hasSuffix(", empty"), tuesday.label)
            XCTAssertTrue(element(app, "planner-mon-dinner").label.hasSuffix(", empty"))
            XCTAssertFalse(element(app, "cheffy-add").exists)
        }
    }

    func testHeaderButton() {
        for light in [false, true] {
            let app = launch("week", "plan", light: light)
            appears(element(app, "planner-cheffy"))
            XCTAssertGreaterThanOrEqual(element(app, "planner-cheffy").frame.height, 44)
            shoot("cheffy-header-\(light ? "light" : "dark")")
        }
    }

    /// The recipe opens on the tab, and closing it brings the same preview back.
    func testViewingARecipe_keepsThePreview() {
        let app = launch("week", "plan")
        openForm(app)
        submit(app)
        let view = element(app, "cheffy-view-wed-dinner")
        appears(view)
        view.tap()
        appears(element(app, "harness-recipe"))
        XCTAssertFalse(element(app, "cheffy-add").exists)
        app.buttons["Back to the planner"].tap()
        appears(view)
        XCTAssertTrue(element(app, "cheffy-add").isEnabled)
    }

    /// C9, C10
    func testConsent() {
        let app = launch("week", "consent")
        openForm(app)
        let avoid = element(app, "cheffy-avoid")
        scroll(app, to: avoid)
        avoid.tap()
        avoid.typeText("olives")
        app.buttons["Done"].firstMatch.tap()
        submit(app)
        appears(app.buttons["Not now"])
        shoot("cheffy-consent")
        app.buttons["Not now"].tap()
        appears(avoid)
        XCTAssertEqual(avoid.value as? String, "olives")
        submit(app)
        appears(app.buttons["Allow"])
        app.buttons["Allow"].tap()
        appears(element(app, "cheffy-add"))
    }

    /// C30
    func testWorking_thenClosedAndOpenedAgain() {
        let app = launch("week", "slow")
        openForm(app)
        submit(app)
        let working = element(app, "cheffy-working")
        appears(working)
        shoot("cheffy-working")
        app.navigationBars.firstMatch.swipeDown(velocity: .fast)
        sleep(1)
        XCTAssertTrue(working.exists, "a swipe closed it while waiting")
        element(app, "cheffy-close").tap()
        XCTAssertTrue(working.waitForNonExistence(timeout: 5))
        openForm(app)
        XCTAssertFalse(working.exists)
    }

    /// C6
    func testNotAMember() {
        let app = launch("week", "notMember")
        appears(element(app, "planner-cheffy"))
        element(app, "planner-cheffy").tap()
        appears(app.staticTexts["Cheffy comes with Cook+"])
        appears(app.buttons["Get Cook+"])
        XCTAssertFalse(element(app, "cheffy-submit").exists)
        shoot("cheffy-members")
    }

    func testProblem_andBack() {
        let app = launch("week", "problem")
        openForm(app)
        submit(app)
        appears(element(app, "cheffy-retry"))
        shoot("cheffy-problem")
        element(app, "cheffy-back").tap()
        appears(element(app, "cheffy-minutes"))
    }

    func testPreviewWithFewerMeals() {
        let app = launch("empty", "partial")
        openForm(app, "planner-cheffy-empty")
        submit(app)
        appears(element(app, "cheffy-add"))
        appears(app.staticTexts["Some recipes couldn't be loaded, so Cheffy chose from the rest."])
        shoot("cheffy-preview-fewer")
    }

    /// C34: everything can be reached.
    func testLargestText() {
        let app = launch("week", "plan", largest: true)
        appears(element(app, "planner-cheffy"))
        shoot("cheffy-header-largest-text")
        openForm(app)
        shoot("cheffy-form-largest-text")
        for id in ["cheffy-minutes", "cheffy-servings", "cheffy-avoid", "cheffy-notes"] { scroll(app, to: element(app, id)) }
        submit(app)
        appears(element(app, "cheffy-view-wed-dinner"))
        shoot("cheffy-preview-largest-text")
        scroll(app, to: element(app, "cheffy-view-wed-dinner"))
        scroll(app, to: element(app, "cheffy-remove-wed-dinner"))
        scroll(app, to: element(app, "cheffy-add"))
        element(app, "cheffy-add").tap()
        XCTAssertTrue(element(app, "cheffy-add").waitForNonExistence(timeout: 5))
    }
}
