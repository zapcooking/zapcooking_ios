import XCTest

/// The chef hat after a member's name on a profile, in light and dark.
///
/// Launches into `-ProfileRecipesHarness <scenario>` (DEBUG): the real
/// `ProfileView`, no login, with a made-up membership answer and App Store
/// country. Screenshots are kept for export to `docs/screenshots/profile/`.
final class MemberBadgeScreenshotsUITests: XCTestCase {

    override func setUp() {
        continueAfterFailure = false
    }

    override func tearDown() {
        XCUIDevice.shared.appearance = .light
    }

    private func open(
        _ scenario: String, appearance: XCUIDevice.Appearance, largestText: Bool
    ) -> XCUIApplication {
        XCUIDevice.shared.appearance = appearance
        let app = XCUIApplication()
        // The app has its own light and dark setting, and starts dark.
        app.launchArguments = [
            "-ProfileRecipesHarness", scenario,
            "-wisp_settings_color_scheme", appearance == .dark ? "dark" : "light",
        ]
        if largestText {
            app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        }
        app.launch()
        XCTAssertTrue(app.buttons["Recipes"].waitForExistence(timeout: 20),
                      "profile not found:\n\(app.debugDescription)")
        return app
    }

    private func check(_ scenario: String, labels: [String], followsYou: Bool = false, largestText: Bool = false) {
        for (name, appearance) in [("light", XCUIDevice.Appearance.light), ("dark", .dark)] {
            let app = open(scenario, appearance: appearance, largestText: largestText)
            let badge = app.images["member-badge"]
            if labels.isEmpty {
                XCTAssertFalse(badge.waitForExistence(timeout: 3), "there is a badge")
            } else {
                XCTAssertTrue(badge.waitForExistence(timeout: 5), "no badge:\n\(app.debugDescription)")
                XCTAssertTrue(labels.contains(badge.label), "label is \(badge.label)")
                XCTAssertFalse(app.buttons["member-badge"].exists, "the badge is a button")
                XCTAssertTrue(app.windows.firstMatch.frame.contains(badge.frame), "the badge is cut off")
            }
            if followsYou {
                let follows = app.staticTexts["Follows you"]
                XCTAssertTrue(follows.waitForExistence(timeout: 5), "no \"Follows you\"")
                XCTAssertTrue(app.windows.firstMatch.frame.contains(follows.frame), "\"Follows you\" is cut off")
                XCTAssertFalse(follows.frame.intersects(badge.frame), "the badge covers \"Follows you\"")
            }
            if largestText {
                // The name in the header, not the one in the bar above it.
                let names = app.staticTexts.matching(NSPredicate(format: "label == 'Nonna'")).allElementsBoundByIndex
                let name = names.map(\.frame).max { $0.minY < $1.minY } ?? .zero
                XCTAssertGreaterThan(name.width, name.height, "the name is squeezed: \(name)")
                XCTAssertGreaterThanOrEqual(badge.frame.minY, name.maxY, "the badge isn't under the name")
            }
            let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            shot.name = "member-badge-\(scenario)\(largestText ? "-largest-text" : "")-\(name)"
            shot.lifetime = .keepAlways
            add(shot)
            app.terminate()
        }
    }

    func testMember() { check("member", labels: ["Cook+"]) }
    func testMemberWithALongName() { check("memberLongName", labels: ["Cook+"]) }
    func testMemberWhoFollowsYou() {
        check("memberFollowsYou", labels: ["Cook+"], followsYou: true)
    }
    func testLongNameWithACustomEmoji() {
        check("memberEmojiName", labels: ["Cook+"], followsYou: true)
    }
    func testLargestText() {
        check("memberFollowsYou", labels: ["Cook+"], followsYou: true, largestText: true)
    }
    func testFounderOnMyOwnProfile() { check("founder", labels: ["Founders Club"]) }
    func testProKitchen() { check("proKitchen", labels: ["Cook+"]) }
    func testNotAMember() { check("other", labels: []) }
    func testMemberOutsideTheUS() { check("memberAbroad", labels: []) }

    /// The country arrives, then changes, while the profile is open.
    func testCountryChangesWhileTheProfileIsOpen() {
        let app = open("memberCountryChanges", appearance: .light, largestText: false)
        let badge = app.images["member-badge"]
        XCTAssertFalse(badge.waitForExistence(timeout: 3), "a badge before the country is known")
        app.buttons["Country: USA"].tap()
        XCTAssertTrue(badge.waitForExistence(timeout: 5), "no badge once the country is the US")
        app.buttons["Country: GBR"].tap()
        XCTAssertTrue(badge.waitForNonExistence(timeout: 2), "the badge stays after leaving the US")
    }
}
