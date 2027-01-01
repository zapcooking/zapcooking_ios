import XCTest

/// The meal planner screen, in `-PlannerHarness <scenario>` (DEBUG): the real
/// `PlannerView` and store with made-up relays, recipes and a new key.
///
/// Screenshots are kept in the result bundle for `docs/screenshots/planner/`. Run on
/// an iPhone and an iPad.
final class PlannerScreenUITests: XCTestCase {

    override func setUp() { continueAfterFailure = false }

    @discardableResult
    private func launch(_ scenario: String, light: Bool = false, largest: Bool = false) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-PlannerHarness", scenario, "-wisp_settings_color_scheme", light ? "light" : "dark"]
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

    private func shoot(_ name: String) {
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }

    private func wait(_ element: XCUIElement, label: String, file: StaticString = #filePath, line: UInt = #line) {
        let matches = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == %@", label), object: element)
        XCTAssertEqual(XCTWaiter.wait(for: [matches], timeout: 10), .completed, "\(element.label)", file: file, line: line)
    }

    /// Taps a meal, scrolling to it first.
    private func open(_ app: XCUIApplication, _ id: String) {
        let meal = element(app, id)
        XCTAssertTrue(meal.waitForExistence(timeout: 10))
        for _ in 0..<8 where !meal.isHittable || meal.frame.maxY > app.frame.maxY - 60 { app.swipeUp(velocity: .slow) }
        for _ in 0..<8 where !meal.isHittable { app.swipeDown(velocity: .slow) }
        meal.tap()
    }

    // MARK: - Weeks

    /// U12, U18: today is marked and scrolled to, and each meal is one item.
    func testWeek() {
        for light in [false, true] {
            let app = launch("week", light: light)
            let dinner = element(app, "planner-fri-dinner")
            XCTAssertTrue(dinner.waitForExistence(timeout: 10))
            XCTAssertEqual(dinner.label, "Friday dinner, Eating out")
            XCTAssertEqual(element(app, "planner-fri-snack").label, "Friday snack, empty")
            XCTAssertEqual(element(app, "planner-day-fri").label, "Friday, Today, Dec 18")
            XCTAssertGreaterThanOrEqual(dinner.frame.height, 44)
            sleep(1)
            XCTAssertTrue(dinner.isHittable, "not scrolled to today")
            shoot("week-today-\(light ? "light" : "dark")")
            for _ in 0..<4 { app.swipeDown() }
            sleep(1)
            shoot("week-\(light ? "light" : "dark")")
        }
    }

    /// U18: names wrap at the largest text size, and everything can be reached.
    func testLargestText() {
        let app = launch("week", largest: true)
        let soup = element(app, "planner-thu-dinner")
        XCTAssertTrue(soup.waitForExistence(timeout: 10))
        XCTAssertGreaterThan(soup.frame.height, 150, "a long name should wrap")
        sleep(1)
        shoot("week-largest-text")
        app.swipeDown()
        sleep(1)
        shoot("week-largest-text-thursday")
        open(app, "planner-fri-dinner")
        XCTAssertTrue(app.textFields["planner-editor-text"].waitForExistence(timeout: 10))
        sleep(1)
        shoot("meal-editor-largest-text")
    }

    /// U4
    func testEmptyWeek() {
        let app = launch("empty")
        XCTAssertTrue(app.staticTexts["Nothing planned this week"].waitForExistence(timeout: 10))
        for _ in 0..<4 { app.swipeDown() }
        sleep(1)
        shoot("empty")
        XCTAssertTrue(app.buttons["planner-mon-dinner"].exists)
    }

    /// U5
    func testNotConfirmedWithoutAPlan() {
        let app = launch("notConfirmed")
        XCTAssertTrue(app.staticTexts["This week couldn't be loaded. Check your connection and try again."].waitForExistence(timeout: 15))
        XCTAssertTrue(app.buttons["Try again"].exists)
        XCTAssertFalse(element(app, "planner-mon-dinner").exists)
        XCTAssertFalse(app.staticTexts["Nothing planned this week"].exists)
        shoot("not-confirmed")
        app.buttons["Try again"].tap()
        XCTAssertTrue(app.staticTexts["This week couldn't be loaded. Check your connection and try again."].waitForExistence(timeout: 15))
    }

    /// U6, U17
    func testNotConfirmedWithAPlan() {
        let app = launch("notConfirmedPlan")
        let dinner = element(app, "planner-fri-dinner")
        XCTAssertTrue(dinner.waitForExistence(timeout: 15))
        XCTAssertTrue(app.staticTexts["We couldn't check for newer changes to this week, so you can't edit it yet."].exists)
        XCTAssertFalse(app.buttons["planner-fri-dinner"].exists, "must not be a button")
        sleep(1)
        shoot("not-confirmed-with-plan")
        dinner.tap()
        XCTAssertFalse(app.textFields["planner-editor-text"].waitForExistence(timeout: 2))
    }

    /// U7
    func testLocked() {
        let app = launch("locked")
        XCTAssertTrue(app.staticTexts["Couldn't unlock this week's plan"].waitForExistence(timeout: 15))
        XCTAssertTrue(app.buttons["Try again"].exists)
        XCTAssertFalse(element(app, "planner-mon-dinner").exists)
        shoot("locked")
    }

    /// U8
    func testReadOnly() {
        let app = launch("readOnly")
        XCTAssertTrue(app.staticTexts["This week was created by a newer version of Zap Cooking and is read-only here."].waitForExistence(timeout: 15))
        let dinner = element(app, "planner-fri-dinner")
        XCTAssertEqual(dinner.label, "Friday dinner, Eating out")
        XCTAssertFalse(app.buttons["planner-fri-dinner"].exists)
        sleep(1)
        shoot("read-only")
        dinner.tap()
        XCTAssertFalse(app.textFields["planner-editor-text"].waitForExistence(timeout: 2))
    }

    // MARK: - Editing

    /// U9, and the picker's Saved list with U14 and U15.
    func testAddReplaceAndClearAMeal() {
        let app = launch("week")
        let id = "planner-fri-snack"
        open(app, id)
        let field = app.textFields["planner-editor-text"]
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        XCTAssertTrue(app.navigationBars["Friday · Snack"].exists)
        XCTAssertFalse(app.buttons["planner-editor-save"].isEnabled)
        sleep(1)
        shoot("meal-editor")
        field.tap()
        field.typeText("Popcorn ")
        app.buttons["planner-editor-save"].tap()
        wait(element(app, id), label: "Friday snack, Popcorn")

        open(app, id)
        app.buttons["planner-editor-recipe"].tap()
        XCTAssertTrue(app.buttons["Shakshuka"].waitForExistence(timeout: 10), app.debugDescription)
        sleep(1)
        shoot("recipe-picker")
        let search = app.textFields["planner-picker-search"]
        search.tap()
        search.typeText("zzz")
        XCTAssertTrue(app.staticTexts["No recipes match “zzz”."].waitForExistence(timeout: 5))
        search.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 3) + "pie")
        let lost = app.buttons["grandmas-lost-pie"]
        XCTAssertTrue(lost.waitForExistence(timeout: 5), "a recipe that can't be found stays in the list")
        lost.tap()
        wait(element(app, id), label: "Friday snack, grandmas-lost-pie")

        open(app, id)
        app.buttons["planner-editor-clear"].tap()
        wait(element(app, id), label: "Friday snack, empty")
    }

    /// U10
    func testNotes() {
        let app = launch("week")
        let note = app.buttons["Friday notes"]
        XCTAssertTrue(note.waitForExistence(timeout: 10))
        XCTAssertEqual(note.value as? String, "Book a table for 7.")
        note.tap()
        let field = element(app, "planner-editor-text")
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        field.tap()
        field.typeText(" Bring wine")
        app.buttons["planner-editor-save"].tap()
        let changed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value CONTAINS 'Bring wine'"), object: note)
        XCTAssertEqual(XCTWaiter.wait(for: [changed], timeout: 10), .completed)
    }

    /// 3.2.3: swiping down or tapping Cancel asks first when the text was changed.
    func testAsksBeforeDiscarding() {
        let app = launch("week")
        open(app, "planner-fri-snack")
        let field = app.textFields["planner-editor-text"]
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        let bar = app.navigationBars["Friday · Snack"]
        func swipeDown() {
            let top = bar.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.3))
            top.press(forDuration: 0.05, thenDragTo: top.withOffset(CGVector(dx: 0, dy: 700)))
        }
        swipeDown()
        XCTAssertTrue(field.waitForNonExistence(timeout: 5), "an unchanged editor just closes")

        open(app, "planner-fri-snack")
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        field.tap()
        field.typeText("Popcorn")
        swipeDown()
        // On iPad the keyboard makes the sheet taller, and the first swipe only
        // brings it back to half height.
        if !app.buttons["Discard changes"].waitForExistence(timeout: 3) { swipeDown() }
        XCTAssertTrue(app.buttons["Discard changes"].waitForExistence(timeout: 5), app.debugDescription)
        shoot("discard")
        app.buttons["Discard changes"].tap()
        XCTAssertTrue(field.waitForNonExistence(timeout: 5))
        XCTAssertEqual(element(app, "planner-fri-snack").label, "Friday snack, empty")
    }

    /// U11
    func testNotSaved() {
        let app = launch("notSaved")
        open(app, "planner-fri-snack")
        let field = app.textFields["planner-editor-text"]
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        field.tap()
        field.typeText("Popcorn")
        app.buttons["planner-editor-save"].tap()
        let notice = app.staticTexts["Your changes to this week aren't saved yet. Check your connection and try again."]
        XCTAssertTrue(notice.waitForExistence(timeout: 20))
        XCTAssertEqual(element(app, "planner-fri-snack").label, "Friday snack, Popcorn")
        shoot("not-saved")
        app.buttons["Next week"].tap()
        wait(element(app, "planner-week"), label: "Week 52 (Dec 21–27)")
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'Week 51' AND label CONTAINS 'saved yet'")).firstMatch.waitForExistence(timeout: 5),
                      app.debugDescription)
        shoot("not-saved-other-week")
        app.buttons["planner-today"].tap()
        wait(element(app, "planner-week"), label: "Week 51 (Dec 14–20)")
    }

    private func addPopcorn(_ app: XCUIApplication) {
        open(app, "planner-fri-snack")
        let field = app.textFields["planner-editor-text"]
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        field.tap()
        field.typeText("Popcorn")
        app.buttons["planner-editor-save"].tap()
    }

    /// #301: the same meal changed on another device. Both versions can be looked at,
    /// and nothing can be edited until one is chosen.
    func testChoosingBetweenTwoVersions() {
        for (button, label, light) in [
            ("planner-conflict-keep", "Friday snack, Popcorn", false),
            ("planner-conflict-use", "Friday snack, Fruit", true),
        ] {
            let app = launch("conflict", light: light)
            addPopcorn(app)
            let notice = element(app, "planner-notice-conflict")
            XCTAssertTrue(notice.waitForExistence(timeout: 30), app.debugDescription)
            XCTAssertTrue(notice.label.hasPrefix("Friday snack was changed here and somewhere else"), notice.label)
            let snack = element(app, "planner-fri-snack")
            wait(snack, label: "Friday snack, Popcorn")
            XCTAssertFalse(app.buttons["planner-fri-snack"].exists, "must not be a button")
            sleep(1)
            shoot("conflict-mine-\(light ? "light" : "dark")")
            app.buttons["planner-conflict-see"].tap()
            wait(snack, label: "Friday snack, Fruit")
            wait(element(app, "planner-conflict-showing"), label: "Showing the other version")
            sleep(1)
            shoot("conflict-other-\(light ? "light" : "dark")")
            XCTAssertEqual(element(app, "planner-thu-lunch").label, "Thursday lunch, Salad")

            app.buttons["Next week"].tap()
            let open = app.buttons["Open"]
            XCTAssertTrue(open.waitForExistence(timeout: 10), app.debugDescription)
            open.tap()
            app.buttons[button].tap()
            XCTAssertTrue(notice.waitForNonExistence(timeout: 20))
            wait(snack, label: label)
            XCTAssertTrue(app.buttons["planner-fri-snack"].waitForExistence(timeout: 5))
            app.terminate()
        }
    }

    func testConflictLargestText() {
        let app = launch("conflict", largest: true)
        addPopcorn(app)
        let notice = element(app, "planner-notice-conflict")
        XCTAssertTrue(notice.waitForExistence(timeout: 30), app.debugDescription)
        for _ in 0..<12 where !notice.isHittable { app.swipeDown() }
        sleep(1)
        shoot("conflict-largest-text")
        let keep = app.buttons["planner-conflict-keep"]
        for _ in 0..<8 where !keep.isHittable { app.swipeUp(velocity: .slow) }
        keep.tap()
        XCTAssertTrue(notice.waitForNonExistence(timeout: 20))
    }

    /// #301: a change that couldn't be sent is still there after the app was closed, and
    /// is then saved without the cook doing anything.
    func testUnsentChangeSurvivesClosingTheApp() {
        var app = launch("closed")
        addPopcorn(app)
        wait(element(app, "planner-fri-snack"), label: "Friday snack, Popcorn")
        app.terminate()

        app = launch("reopened")
        wait(element(app, "planner-fri-snack"), label: "Friday snack, Popcorn")
        XCTAssertTrue(app.staticTexts["Saving…"].waitForNonExistence(timeout: 30))
        XCTAssertFalse(element(app, "planner-notice-saveFailed").exists)
        app.terminate()

        // Saved, so nothing is left on the phone to bring back.
        app = launch("reopened")
        wait(element(app, "planner-fri-snack"), label: "Friday snack, empty")
    }

    // MARK: - Picker

    /// U16
    func testPickerClosesOnAccountSwitch() {
        let app = launch("switching")
        XCTAssertTrue(app.staticTexts["first account"].exists)
        open(app, "planner-mon-snack")
        let add = app.buttons["planner-editor-recipe"]
        XCTAssertTrue(add.waitForExistence(timeout: 10))
        add.tap()
        XCTAssertTrue(app.buttons["Shakshuka"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["second account"].waitForExistence(timeout: 20))
        XCTAssertTrue(app.buttons["Shakshuka"].waitForNonExistence(timeout: 5), "still shows the first account's recipes")
        XCTAssertFalse(app.textFields["planner-picker-search"].exists)
        open(app, "planner-mon-snack")
        XCTAssertTrue(add.waitForExistence(timeout: 10))
        add.tap()
        XCTAssertTrue(app.textFields["planner-picker-search"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["Shakshuka"].waitForExistence(timeout: 3), "the second account sees the first one's recipes")
    }

    /// U14: nothing saved and couldn't load are different.
    func testPickerWithoutRecipes() {
        for (scenario, text, button) in [
            ("savedEmpty", "No saved recipes yet.", "Browse recipes to save some"),
            ("savedFailed", "Your saved recipes couldn't be loaded.", "Try again"),
        ] {
            let app = launch(scenario)
            open(app, "planner-fri-snack")
            let add = app.buttons["planner-editor-recipe"]
            XCTAssertTrue(add.waitForExistence(timeout: 10))
            add.tap()
            XCTAssertTrue(app.staticTexts[text].waitForExistence(timeout: 10), app.debugDescription)
            XCTAssertTrue(app.buttons[button].exists)
            shoot("recipe-picker-\(scenario)")
            app.buttons[button].tap()
            if scenario == "savedEmpty" {
                XCTAssertTrue(element(app, "harness-went").waitForExistence(timeout: 5))
            } else {
                XCTAssertTrue(app.staticTexts[text].waitForExistence(timeout: 10))
            }
        }
    }
}
