import XCTest

/// Only a real Lightning address gets the Lightning pill; an email and a
/// NIP-05 handle, spelled the same way, stay text.
///
/// Launches into `-AddressPillHarness` (DEBUG). The screenshot is kept in the
/// result bundle for export to `docs/screenshots/invoice/`.
final class AddressPillScreenshotsUITests: XCTestCase {
    func testOnlyTheLightningAddressIsAPill() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-AddressPillHarness", "-UIUserInterfaceStyle", "Dark"]
        app.launch()

        let pills = app.buttons.matching(identifier: "lightning-address-pill")
        XCTAssertTrue(pills.firstMatch.waitForExistence(timeout: 15), "no pill:\n\(app.debugDescription)")
        XCTAssertEqual(pills.count, 1)
        XCTAssertTrue(pills.firstMatch.label.contains("chef@sats.zap.cooking"), "pill reads \"\(pills.firstMatch.label)\"")

        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = "lightning-address-pill-only-when-payable"
        shot.lifetime = .keepAlways
        add(shot)
    }
}
