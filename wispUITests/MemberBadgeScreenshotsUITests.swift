import XCTest

/// The chef hat after a member's name on a profile, in light and dark.
///
/// Launches into `-ProfileRecipesHarness <scenario>` (DEBUG): the real
/// `ProfileView`, no login, with the membership answer seeded. Screenshots are
/// kept for export to `docs/screenshots/profile/`.
final class MemberBadgeScreenshotsUITests: XCTestCase {

    override func setUp() {
        continueAfterFailure = false
    }

    override func tearDown() {
        XCUIDevice.shared.appearance = .light
    }

    private func open(_ scenario: String, appearance: XCUIDevice.Appearance) -> XCUIApplication {
        XCUIDevice.shared.appearance = appearance
        let app = XCUIApplication()
        app.launchArguments = ["-ProfileRecipesHarness", scenario]
        app.launch()
        XCTAssertTrue(app.buttons["Recipes"].waitForExistence(timeout: 20),
                      "profile not found:\n\(app.debugDescription)")
        return app
    }

    private func check(_ scenario: String, labels: [String]) {
        for (name, appearance) in [("light", XCUIDevice.Appearance.light), ("dark", .dark)] {
            let app = open(scenario, appearance: appearance)
            let badge = app.images["member-badge"]
            if labels.isEmpty {
                XCTAssertFalse(badge.exists, "a non-member has a badge")
            } else {
                XCTAssertTrue(badge.waitForExistence(timeout: 5), "no badge:\n\(app.debugDescription)")
                XCTAssertTrue(labels.contains(badge.label), "label is \(badge.label)")
                XCTAssertFalse(app.buttons["member-badge"].exists, "the badge is a button")
                XCTAssertTrue(app.windows.firstMatch.frame.contains(badge.frame), "the badge is cut off")
            }
            let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            shot.name = "member-badge-\(scenario)-\(name)"
            shot.lifetime = .keepAlways
            add(shot)
            app.terminate()
        }
    }

    // The label depends on the simulator's App Store country.
    func testMember() { check("member", labels: ["Cook+", "Member"]) }
    func testMemberWithALongName() { check("memberLongName", labels: ["Cook+", "Member"]) }
    func testFounderOnMyOwnProfile() { check("founder", labels: ["Founders Club"]) }
    func testProKitchen() { check("proKitchen", labels: ["Cook+", "Member"]) }
    func testNotAMember() { check("other", labels: []) }
}
