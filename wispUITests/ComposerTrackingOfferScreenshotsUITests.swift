import XCTest

/// Screenshot and end-to-end UI evidence for the composer's URL tracking-tag
/// removal offer:
/// - Single tracked link (`youtu.be/...?is=...`, dmnyc/sidecar#844) surfaces
///   "Remove tracking tags"; one tap strips `?is=` and retires the row.
/// - Multiple tracked links surface "Remove tracking tags from 2 links"; one
///   tap cleans both and retires the row.
/// - Clean links (including Amazon affiliate `tag=`) surface no offer row.
final class ComposerTrackingOfferScreenshotsUITests: XCTestCase {

    override func setUp() {
        continueAfterFailure = false
    }

    private func launchComposer() -> (app: XCUIApplication, editor: XCUIElement) {
        let app = XCUIApplication()
        app.launchArguments = ["-ComposerDragHarness"]
        app.launch()
        let order = app.staticTexts["harness-order"]
        XCTAssertTrue(order.waitForExistence(timeout: 15), "harness did not come up")
        let editor = app.textViews.firstMatch
        XCTAssertTrue(
            editor.waitForExistence(timeout: 5),
            "composer editor not found:\n\(app.debugDescription)"
        )
        editor.tap()
        return (app, editor)
    }

    private func attachScreen(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }

    func testSingleTrackedYouTubeLinkOffersAndCleansOnTap() {
        let (app, editor) = launchComposer()
        editor.typeText("Watch https://youtu.be/myzwHDf3NhY?is=OtazFbXqgHhK-62q")
        let offer = app.buttons["Remove tracking tags"].firstMatch
        XCTAssertTrue(
            offer.waitForExistence(timeout: 5),
            "YouTube ?is= share link should surface the tracking-tag offer"
        )
        attachScreen(app, "composer-tracking-offer-single")

        offer.tap()
        XCTAssertTrue(
            offer.waitForNonExistence(timeout: 5),
            "tapping Remove tracking tags should hide the offer row"
        )
        let after = (editor.value as? String) ?? ""
        XCTAssertEqual(after, "Watch https://youtu.be/myzwHDf3NhY")
        attachScreen(app, "composer-tracking-offer-cleaned")
    }

    func testMultipleTrackedLinksShowCountAndCleanAll() {
        let (app, editor) = launchComposer()
        editor.typeText(
            "https://youtu.be/myzwHDf3NhY?is=abc https://zap.cooking/r?id=7&utm_source=ig"
        )
        let offer = app.buttons["Remove tracking tags from 2 links"].firstMatch
        XCTAssertTrue(
            offer.waitForExistence(timeout: 5),
            "two tracked links should show the plural count label"
        )
        attachScreen(app, "composer-tracking-offer-multiple")

        offer.tap()
        XCTAssertTrue(
            offer.waitForNonExistence(timeout: 5),
            "tapping the multi-link offer should clean all links and hide the row"
        )
        let after = (editor.value as? String) ?? ""
        XCTAssertEqual(after, "https://youtu.be/myzwHDf3NhY https://zap.cooking/r?id=7")
    }

    func testCleanAndAffiliateLinksOfferNothing() {
        let (app, editor) = launchComposer()
        editor.typeText("https://www.amazon.com/dp/B000?tag=chef-20")
        let offer = app.buttons["compose-remove-tracking"]
        _ = offer.waitForExistence(timeout: 2)
        XCTAssertFalse(
            offer.exists,
            "Amazon affiliate tag= must not surface the tracking-tag offer"
        )
    }
}
