import XCTest

/// The Recipes tab with one author filling the newest pages. Launches into
/// `-RecipeFeedSpreadHarness` (DEBUG): the real tab and paging, made-up recipes.
final class RecipeFeedSpreadUITests: XCTestCase {

    override func setUp() {
        continueAfterFailure = true
    }

    private func launch(_ scenario: String) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-RecipeFeedSpreadHarness", scenario]
        app.launch()
        XCTAssertTrue(app.staticTexts["harness-order"].waitForExistence(timeout: 20))
        return app
    }

    /// Who made each card, in order: "A" is the archive.
    private func order(_ app: XCUIApplication) -> String { app.staticTexts["harness-order"].label }

    private func waitForCards(_ app: XCUIApplication, atLeast count: Int) -> Bool {
        let enough = NSPredicate { _, _ in self.order(app).count >= count }
        return XCTWaiter().wait(for: [expectation(for: enough, evaluatedWith: nil)], timeout: 15) == .completed
    }

    private func worstBlock(_ order: String) -> Int {
        let cards = Array(order)
        return stride(from: 0, to: cards.count, by: 20).map { start in
            cards[start..<min(start + 20, cards.count)].filter { $0 == "A" }.count
        }.max() ?? 0
    }

    private func shot(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func testArchiveBatch_isSpreadOutAndKeepsLoading() {
        let app = launch("archive")
        XCTAssertTrue(waitForCards(app, atLeast: 20), order(app))
        shot("recipe-feed-spread-top")
        XCTAssertLessThanOrEqual(worstBlock(order(app)), 4, order(app))

        // To the end of what's loaded, several times over: it never stalls.
        for _ in 0..<3 {
            let before = order(app)
            // A swipe passes about 6 cards. Enough of them to get past every card there is.
            for _ in 0..<(before.count / 4) where order(app).count == before.count { app.swipeUp(velocity: .fast) }
            XCTAssertTrue(waitForCards(app, atLeast: before.count + 1), "stalled at \(before.count) cards")
            XCTAssertTrue(order(app).hasPrefix(before), "cards moved")
        }
        shot("recipe-feed-spread-scrolled")
        XCTAssertLessThanOrEqual(worstBlock(order(app)), 4, order(app))
    }

    /// Scrolled down while the recipes in between are still loading. They arrive,
    /// and the card being read doesn't move.
    func testFillWhileScrolledDown_keepsTheCardInPlace() {
        let app = launch("gap")
        XCTAssertTrue(waitForCards(app, atLeast: 100), order(app))
        // Past the first block, which is the same with or without the fill.
        for _ in 0..<7 { app.swipeUp() }
        let recipes = app.buttons.matching(NSPredicate(format: "label CONTAINS ' recipe '"))
        let middle = app.windows.firstMatch.frame.midY
        // The nearest one: the middle itself can fall between two rows.
        guard let card = recipes.allElementsBoundByIndex.min(by: { abs($0.frame.midY - middle) < abs($1.frame.midY - middle) })
        else { return XCTFail("no card on screen") }
        let label = card.label, frame = card.frame, before = order(app).count
        shot("recipe-feed-fill-before")

        app.buttons["harness-answer"].tap()
        XCTAssertTrue(waitForCards(app, atLeast: before + 1), "the fill never arrived")
        shot("recipe-feed-fill-after")
        XCTAssertEqual(app.buttons[label].firstMatch.frame, frame)
        XCTAssertLessThanOrEqual(worstBlock(order(app)), 4, order(app))
    }

    func testMixedBatch() {
        let app = launch("mixed")
        XCTAssertTrue(waitForCards(app, atLeast: 50))
        XCTAssertTrue(order(app).hasPrefix("AcccccccccccA"), order(app))
        shot("recipe-feed-spread-mixed")
    }

    func testSmallCatalog_showsEverythingAndOpensARecipe() {
        let app = launch("small")
        XCTAssertTrue(waitForCards(app, atLeast: 9), order(app))
        XCTAssertEqual(order(app), "AAAAccAAA")
        shot("recipe-feed-spread-small")
        app.buttons["Archive recipe 0"].tap()
        XCTAssertTrue(app.staticTexts["opened-recipe"].waitForExistence(timeout: 5))
        XCTAssertEqual(app.staticTexts["opened-recipe"].label, "Opened r0")
    }
}
