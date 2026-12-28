import XCTest

/// What the chat room screens say when the relay refuses a change or doesn't answer.
final class RoomChangesUITests: XCTestCase {
    private let noAnswer = "The relay didn't answer in time, so we don't know if it worked. Try again."
    private let refusal = "The relay rejected the request: restricted: not allowed"
    private var look = "light"

    override func setUp() { continueAfterFailure = false }

    private func open(_ button: String, answers: String) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-RoomChangesHarness", "-RoomChangesAnswers", answers, "-wisp_settings_color_scheme", look]
        app.launch()
        XCTAssertTrue(app.buttons[button].waitForExistence(timeout: 15), app.debugDescription)
        app.buttons[button].tap()
        if button == "Open Room info" { expect("Ben (made up)", app) }
        return app
    }

    private func shoot(_ name: String) {
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = "\(name)-\(look)"
        shot.lifetime = .keepAlways
        add(shot)
    }

    private func expect(_ text: String, _ app: XCUIApplication) {
        XCTAssertTrue(app.staticTexts[text].waitForExistence(timeout: 10), app.debugDescription)
    }

    /// Where the member can see it: the keyboard is up.
    private func expectAboveTheKeyboard(_ text: String, _ app: XCUIApplication) {
        expect(text, app)
        let keyboard = app.keyboards.firstMatch
        let label = app.staticTexts[text]
        XCTAssertTrue(label.isHittable, app.debugDescription)
        if keyboard.exists { XCTAssertLessThan(label.frame.maxY, keyboard.frame.minY) }
    }

    private func expectAlert(_ title: String, _ message: String, _ app: XCUIApplication, shot: String) {
        let alert = app.alerts[title]
        XCTAssertTrue(alert.waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertTrue(alert.staticTexts[message].exists, app.debugDescription)
        shoot(shot)
        alert.buttons["OK"].tap()
        XCTAssertTrue(app.alerts.firstMatch.waitForNonExistence(timeout: 5))
    }

    private func memberMenu(_ item: String, _ app: XCUIApplication) {
        let menu = app.buttons["group-member-menu"].firstMatch
        XCTAssertTrue(menu.waitForExistence(timeout: 10), app.debugDescription)
        menu.tap()
        XCTAssertTrue(app.buttons[item].waitForExistence(timeout: 5), app.debugDescription)
        app.buttons[item].tap()
    }

    /// The screen behind the room is drawn again every second.
    func testUnsentTextStays_andAnotherRoomStartsEmpty() {
        for look in ["light", "dark"] {
            self.look = look
            let app = open("Open the room", answers: "none")
            expect("Who brings the rolls?", app)
            app.staticTexts["Who brings the rolls?"].firstMatch.tap()
            expect("Replying to", app)
            let box = app.textViews.firstMatch
            XCTAssertTrue(box.waitForExistence(timeout: 5), app.debugDescription)
            box.tap()
            box.typeText("I do")

            let count = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Redraws: '")).firstMatch
            let before = count.label
            XCTAssertEqual(XCTWaiter().wait(for: [expectation(for: NSPredicate(format: "label != %@", before), evaluatedWith: count)], timeout: 10), .completed)
            sleep(1)
            XCTAssertEqual(box.value as? String, "I do")
            XCTAssertTrue(app.staticTexts["Replying to"].exists)
            shoot("room-unsent-text")

            app.buttons["Show the second room"].tap()
            expect("Second Room", app)
            XCTAssertNotEqual(app.textViews.firstMatch.value as? String, "I do")
            XCTAssertFalse(app.staticTexts["Replying to"].exists)
            shoot("room-second-empty")
        }
    }

    func testLeaving() {
        for look in ["light", "dark"] {
            self.look = look
            let app = open("Open Room info", answers: "none")
            if !app.buttons["Leave group"].waitForExistence(timeout: 5) || !app.buttons["Leave group"].isHittable { app.swipeUp() }
            app.buttons["Leave group"].tap()
            XCTAssertTrue(app.buttons["Leave"].firstMatch.waitForExistence(timeout: 5))
            app.buttons["Leave"].firstMatch.tap()
            expect("You may still be a member. \(noAnswer)", app)
            app.swipeUp()
            XCTAssertTrue(app.buttons["Remove from my list"].isHittable, app.debugDescription)
            shoot("leave-no-answer")
        }
    }

    func testPromotingAndRemoving() {
        for look in ["light", "dark"] {
            self.look = look
            let app = open("Open Room info", answers: "no,none,no,none")
            memberMenu("Promote to admin", app)
            expectAlert("Couldn't promote that member", refusal, app, shot: "promote-refused")
            memberMenu("Promote to admin", app)
            expectAlert("We couldn't confirm the promotion", noAnswer, app, shot: "promote-no-answer")
            for (title, message, shot) in [("Couldn't remove that member", refusal, "remove-refused"),
                                           ("We couldn't confirm the removal", noAnswer, "remove-no-answer")] {
                memberMenu("Remove & ban", app)
                let confirm = app.buttons["confirm-remove-group-member"].firstMatch
                XCTAssertTrue(confirm.waitForExistence(timeout: 5), app.debugDescription)
                confirm.tap()
                expectAlert(title, message, app, shot: shot)
            }
        }
    }

    /// A code works once, so the old link must go when the next one is refused.
    func testARefusedInvite_clearsTheOldLink() {
        for look in ["light", "dark"] {
            self.look = look
            let app = open("Open Room info", answers: "yes,no")
            let invite = app.buttons["Generate invite link"]
            XCTAssertTrue(invite.waitForExistence(timeout: 10))
            invite.tap()
            expect("New invite:", app)
            shoot("invite-made")
            invite.tap()
            XCTAssertTrue(app.staticTexts["New invite:"].waitForNonExistence(timeout: 10))
            app.swipeUp()
            expect("Invite failed. \(refusal)", app)
            shoot("invite-refused")
        }
    }

    func testATappedLink() {
        for look in ["light", "dark"] {
            self.look = look
            let app = open("Tap a room link", answers: "no,none")
            expectAlert("Couldn't join the room", refusal, app, shot: "link-refused")
            app.buttons["Tap a room link"].tap()
            expectAlert("We couldn't confirm that you joined", noAnswer, app, shot: "link-no-answer")
            XCTAssertTrue(app.staticTexts["Rooms: 1"].exists)
        }
    }

    func testJoiningByLink() {
        for look in ["light", "dark"] {
            self.look = look
            let app = open("Open Join room", answers: "none,no")
            let field = app.textViews.firstMatch.exists ? app.textViews.firstMatch : app.textFields.firstMatch
            XCTAssertTrue(field.waitForExistence(timeout: 5), app.debugDescription)
            field.tap()
            field.typeText("wss://made-up.relay.test'another-group")
            app.buttons["Join"].tap()
            expectAboveTheKeyboard(noAnswer, app)
            shoot("join-no-answer")
            app.buttons["Join"].tap()
            expect("Join failed. \(refusal)", app)
        }
    }

    /// The first try gets no answer (it's sent twice), the second is accepted but its settings aren't answered.
    func testANewRoom() {
        for look in ["light", "dark"] {
            self.look = look
            let app = open("Open New room", answers: "none,none,yes,none,no,yes")
            let name = app.textFields["Name"]
            XCTAssertTrue(name.waitForExistence(timeout: 5))
            name.tap()
            name.typeText("Bread")
            app.buttons["Create"].tap()
            expectAboveTheKeyboard(noAnswer, app)
            shoot("create-no-answer")
            app.buttons["Create"].tap()
            expectAboveTheKeyboard("The room was created, but we don't know if its name and privacy were saved. Try again.", app)
            shoot("create-settings-no-answer")
            app.buttons["Try again"].tap()
            expectAboveTheKeyboard("The room was created, but its name and privacy weren't saved. \(refusal)", app)
            app.buttons["Try again"].tap()
            expect("Rooms: 2", app)
        }
    }
}
