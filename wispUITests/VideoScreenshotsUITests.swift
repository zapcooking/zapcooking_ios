import XCTest

/// Screenshot evidence for NIP-71 video support (diVine shorts interop).
/// Launches into `-VideoCardHarness` (DEBUG): real `PostCardView` rows for
/// the three feed inputs — the kind-1 quote (benchmark 2), the 34236 video
/// itself, and a kind-6 repost of the quote — plus the video detail screen
/// the embed card opens. No login; the video event is seeded into
/// `VideoCache` so the cards resolve without a relay round-trip (the
/// poster / player still stream the real mp4 from media.divine.video).
/// Screenshots are kept in the result bundle (`.keepAlways`) for export to
/// `docs/screenshots/video/` — UI changes ship screenshots alongside tests
/// (see AGENTS.md).
///
/// Cards are located by their SHORT badge text: the row-level
/// `accessibilityIdentifier` of the harness cascades over descendants, so
/// a dedicated card identifier does not survive into the XCUITest tree.
final class VideoScreenshotsUITests: XCTestCase {

    override func setUp() {
        continueAfterFailure = false
    }

    private func launchHarness() -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-VideoCardHarness"]
        app.launch()
        let badge = app.staticTexts["SHORT"].firstMatch
        XCTAssertTrue(badge.waitForExistence(timeout: 20),
                      "video card did not come up:\n\(app.debugDescription)")
        return app
    }

    /// The embed / row card is one tappable Button whose merged label
    /// contains the SHORT badge text.
    private func videoCard(in app: XCUIApplication) -> XCUIElement {
        app.buttons.matching(
            NSPredicate(format: "label CONTAINS %@", "SHORT")
        ).firstMatch
    }

    private func attach(_ name: String) {
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }

    func testVideoCardsRenderInFeedRows() {
        let app = launchHarness()
        XCTAssertTrue(videoCard(in: app).isHittable, "embed card not tappable")
        attach("video-quote-embed-card")
        app.swipeUp()
        attach("video-direct-and-repost-rows")
    }

    func testEmbedCardOpensVideoDetail() {
        let app = launchHarness()
        let card = videoCard(in: app)
        XCTAssertTrue(card.waitForExistence(timeout: 5))
        card.tap()
        // "Comments" only exists on the video detail screen — the rows'
        // titles would match too early.
        XCTAssertTrue(app.staticTexts["Comments"].waitForExistence(timeout: 20),
                      "video detail did not open:\n\(app.debugDescription)")
        // Give the player a beat to lay out (poster or first frame).
        Thread.sleep(forTimeInterval: 2)
        attach("video-detail")
    }
}
