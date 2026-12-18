import XCTest

/// "Zap N sats instead" on a Lightning invoice card — parity with Sidecar,
/// Android and web. An invoice that can no longer be paid offers to zap the
/// note's author the same amount: an expired one from the start, an already
/// paid one once the wallet says so, and a large one only after its confirm.
/// A card that was paid or zapped here has nothing left to do.
///
/// Launches into `-InvoiceCardHarness <scenario>` (DEBUG): the real card
/// drawing, no login, no wallet. Screenshots are kept in the result bundle
/// (`.keepAlways`) for export to `docs/screenshots/invoice/`.
final class InvoiceCardScreenshotsUITests: XCTestCase {

    override func setUp() {
        continueAfterFailure = false
    }

    private func launch(_ scenario: String) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-InvoiceCardHarness", scenario, "-UIUserInterfaceStyle", "Dark"]
        app.launch()
        XCTAssertTrue(card(in: app).waitForExistence(timeout: 15),
                      "invoice card not found:\n\(app.debugDescription)")
        return app
    }

    private func card(in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: "invoice-card").firstMatch
    }

    private func pill(in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: "invoice-zap-instead").firstMatch
    }

    /// The card alone — a full-screen capture is mostly dead space.
    private func shoot(_ app: XCUIApplication, _ name: String) {
        let full = XCUIScreen.main.screenshot()
        let scale = full.image.scale  // points → pixels
        let frame = card(in: app).frame.insetBy(dx: -8, dy: -8)
        let pixelRect = CGRect(
            x: frame.minX * scale, y: frame.minY * scale,
            width: frame.width * scale, height: frame.height * scale
        )
        let shot: XCTAttachment
        if let cropped = full.image.cgImage?.cropping(to: pixelRect) {
            shot = XCTAttachment(data: UIImage(cgImage: cropped).pngData() ?? Data(),
                                 uniformTypeIdentifier: "public.png")
        } else {
            shot = XCTAttachment(screenshot: full)
        }
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }

    private func assertNoPill(in app: XCUIApplication) {
        XCTAssertFalse(pill(in: app).exists, "a settled card has nothing to do instead")
    }

    /// An invoice that expired before the reader got to it.
    func testExpiredInvoiceOffersZapInstead() {
        let app = launch("expired")
        let pill = pill(in: app)
        XCTAssertTrue(pill.waitForExistence(timeout: 5), "no pill on an expired invoice:\n\(app.debugDescription)")
        XCTAssertTrue(pill.label.contains("Zap 48 sats instead"), "pill reads \"\(pill.label)\"")
        XCTAssertTrue(app.staticTexts["Expired"].exists, "expiry label missing")
        shoot(app, "invoice-zap-instead-expired")
    }

    /// The reader tapped Pay and the wallet answered that it was already paid.
    func testAlreadyPaidInvoiceOffersZapInstead() {
        let app = launch("alreadyPaid")
        let pill = pill(in: app)
        XCTAssertTrue(pill.waitForExistence(timeout: 5), "no pill after an already-paid refusal")
        XCTAssertTrue(pill.label.contains("Zap 48 sats instead"), "pill reads \"\(pill.label)\"")
        XCTAssertEqual(app.staticTexts["invoice-card-error"].label, "This invoice has already been paid.")
        XCTAssertTrue(app.staticTexts["23h left"].exists, "the invoice itself has not expired")
        shoot(app, "invoice-zap-instead-already-paid")
    }

    /// At or above the large-zap threshold the pill waits: outlined first,
    /// "Send zap" once armed.
    func testLargeInvoiceWaitsForItsConfirm() {
        let app = launch("large")
        XCTAssertTrue(pill(in: app).waitForExistence(timeout: 5))
        XCTAssertTrue(pill(in: app).label.contains("Zap 10,000 sats instead"),
                      "pill reads \"\(pill(in: app).label)\"")
        shoot(app, "invoice-zap-instead-large")

        let armed = launch("largeArmed")
        XCTAssertTrue(pill(in: armed).waitForExistence(timeout: 5))
        XCTAssertEqual(pill(in: armed).label, "Send zap")
        shoot(armed, "invoice-zap-instead-large-armed")
    }

    func testPaidAndZappedCardsAreSettled() {
        let paid = launch("paid")
        XCTAssertTrue(paid.staticTexts["Paid ✓"].waitForExistence(timeout: 5))
        assertNoPill(in: paid)
        shoot(paid, "invoice-paid")

        let zapped = launch("zapped")
        XCTAssertTrue(zapped.staticTexts["Zapped ✓"].waitForExistence(timeout: 5))
        assertNoPill(in: zapped)
        shoot(zapped, "invoice-zapped")
    }

    /// The hosted card, as it sits in a note. With no wallet configured a
    /// tap on the pill asks for one — the same gate as the note's own zap.
    func testHostedCardAsksForAWallet() {
        let app = launch("hosted")
        let pill = pill(in: app)
        XCTAssertTrue(pill.waitForExistence(timeout: 5), "the hosted card offers no pill")
        pill.tap()
        XCTAssertTrue(app.buttons["Set Up Wallet"].waitForExistence(timeout: 5),
                      "no wallet-setup prompt:\n\(app.debugDescription)")
    }
}
