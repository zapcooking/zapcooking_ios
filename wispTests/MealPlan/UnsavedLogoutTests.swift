import Foundation
import Testing
@testable import wisp

/// #332: logging out says so before it deletes meal plan changes that aren't saved.
@MainActor
struct UnsavedLogoutTests {

    // MARK: - The steps

    /// A planner that does what the test says.
    @MainActor private final class Fake {
        var left: PlannerSession.Unsent
        var afterSave: PlannerSession.Unsent = .none
        var saves = 0, ends = 0, logouts = 0
        /// Runs while it saves.
        var during: () -> Void = {}

        init(_ left: PlannerSession.Unsent) { self.left = left }

        func ask() -> UnsavedLogout? {
            UnsavedLogout(.init(
                left: { self.left },
                save: { self.saves += 1; self.during(); self.left = self.afterSave },
                end: { self.ends += 1 },
                waiting: { 0 }
            )) { self.logouts += 1 }
        }
    }

    @Test("Nothing unsaved: nothing more is asked")
    func nothing() {
        #expect(Fake(.none).ask() == nil)
    }

    @Test("It saves nothing by itself, and logs out once everything is saved")
    func saves() async throws {
        let planner = Fake(.unsaved), question = try #require(planner.ask())
        #expect(question.step == .ask)
        #expect(planner.saves == 0 && planner.logouts == 0)
        planner.during = { #expect(question.step == .saving) }
        await question.save()
        #expect(planner.saves == 1 && planner.logouts == 1 && planner.ends == 1)
    }

    @Test("Couldn't be saved: nobody is logged out, and it can be tried again")
    func fails() async throws {
        let planner = Fake(.unsaved), question = try #require(planner.ask())
        planner.afterSave = .unsaved
        await question.save()
        #expect(question.step == .failed)
        #expect(planner.logouts == 0 && planner.ends == 0)
        planner.afterSave = .none
        await question.save()
        #expect(planner.logouts == 1)
    }

    @Test("Staying while it saves: the save carries on, and logs nobody out", arguments: [true, false])
    func staysWhileSaving(saved: Bool) async throws {
        let planner = Fake(.unsaved), question = try #require(planner.ask())
        planner.afterSave = saved ? .none : .unsaved
        planner.during = { question.stay() }
        await question.save()
        #expect(planner.logouts == 0 && planner.ends == 0)
        question.leave()
        #expect(planner.logouts == 0)
    }

    @Test("Deleting stops the planner at once, also while it saves, and logs out once", arguments: [true, false])
    func deletes(whileSaving: Bool) async throws {
        let planner = Fake(.unsaved), question = try #require(planner.ask())
        if whileSaving {
            planner.during = { question.leave() }
            await question.save()
        } else {
            question.leave()
        }
        #expect(planner.ends == 1 && planner.logouts == 1)
    }

    @Test("A copy that can't be opened: it asks, and never logs out by itself")
    func unopened() async throws {
        let only = try #require(Fake(.unopened).ask())
        #expect(only.step == .unopened)
        let planner = Fake(.unsaved), question = try #require(planner.ask())
        planner.afterSave = .unopened
        await question.save()
        #expect(question.step == .unopened)
        #expect(planner.logouts == 0)
    }

    @Test("Saved before a button was tapped: it says so, and waits")
    func savedByItself() async throws {
        let planner = Fake(.unsaved), question = try #require(planner.ask())
        question.recheck()
        #expect(question.step == .ask)
        planner.left = .none
        question.recheck()
        #expect(question.step == .saved)
        #expect(planner.logouts == 0)
        question.leave()
        #expect(planner.logouts == 1)
    }

    // MARK: - With the real planner

    private let week = PlannerWorld.week

    private func session(_ world: PlannerWorld) -> PlannerSession {
        PlannerSession(hooks: .init(
            makeStore: { world.store($0) },
            isSignedIn: { world.signedIn.contains($0) },
            isWatchOnly: { _ in false },
            keepRunning: { {} },
            isOn: { true },
            hasUnsent: { world.kept[$0] != nil },
            kept: { world.keptCantBeRead ? .unopened : world.kept[$0] == nil ? .none : .unsaved }
        ))
    }

    private func setReading(_ world: PlannerWorld, _ reading: FakeRelay.Reading) {
        for relay in world.relays.values { relay.reading = reading }
    }

    /// A meal changed while offline.
    private func changedOffline(_ world: PlannerWorld, _ session: PlannerSession, _ me: Keypair) async throws -> PlannerStore {
        world.put(try await world.record(me, at: 100, .text(.mon, .dinner, "Old")))
        let store = try #require(session.store(for: me))
        await world.time.finish { await store.load() }
        setReading(world, .down)
        store.edit(week, .text(.mon, .dinner, "Phone"))
        await world.time.run(until: { store.unsaved[week] == .failed })
        return store
    }

    @Test("Back online, the changes reach a relay before the account is logged out", arguments: [true, false])
    func savesFirst(appWasClosed: Bool) async throws {
        let world = PlannerWorld(), me = try world.account()
        var session = session(world)
        let store = try await changedOffline(world, session, me)
        if appWasClosed {
            store.end()
            session = self.session(world)
        }
        setReading(world, .answers)
        var published: Int?
        let question = try #require(UnsavedLogout(.live(me, session: session)) { published = world.published.count })
        #expect(world.publishAttempts == 0)
        await world.time.finish { await question.save() }
        #expect(published == 1)
        let event = try #require(world.published.last)
        #expect(try await world.plan(event, me)?.text(.mon, .dinner) == "Phone")
        #expect(world.kept.isEmpty)
    }

    @Test("Still offline: the cook stays signed in and the changes are kept")
    func keptWhenItFails() async throws {
        let world = PlannerWorld(), me = try world.account()
        let session = session(world)
        let store = try await changedOffline(world, session, me)
        var logouts = 0
        let question = try #require(UnsavedLogout(.live(me, session: session)) { logouts += 1 })
        await world.time.finish { await question.save() }
        #expect(question.step == .failed)
        question.stay()
        #expect(logouts == 0)
        #expect(world.kept[me.pubkey] != nil)
        setReading(world, .answers)
        await world.time.finish { await store.flush() }
        #expect(world.published.count == 1)
    }

    @Test("Deleting them: nothing is sent afterwards, even if the phone is back online")
    func deletedForGood() async throws {
        let world = PlannerWorld(), me = try world.account()
        let session = session(world)
        _ = try await changedOffline(world, session, me)
        var logouts = 0
        let question = try #require(UnsavedLogout(.live(me, session: session)) { logouts += 1 })
        question.leave()
        setReading(world, .answers)
        session.appDidBecomeActive()
        await world.time.run(60)
        #expect(logouts == 1)
        #expect(world.publishAttempts == 0)
    }

    @Test("A signer that said no is asked again, because the cook tapped Save")
    func asksTheSignerAgain() async throws {
        let world = PlannerWorld(), me = try world.account()
        let session = session(world)
        let store = try #require(session.store(for: me))
        await world.time.finish { await store.load() }
        world.signerRefuses = true
        store.edit(week, .text(.mon, .dinner, "Soup"))
        await world.time.run(until: { store.unsaved[week] == .signerRefused })
        var logouts = 0
        let question = try #require(UnsavedLogout(.live(me, session: session)) { logouts += 1 })
        await world.time.finish { await question.save() }
        #expect(question.step == .failed)
        #expect(world.signerRequests == 2)
        world.signerRefuses = false
        await world.time.finish { await question.save() }
        #expect(logouts == 1)
        #expect(world.published.count == 1)
    }

    @Test("A choice between two versions isn't made for the cook")
    func waitsForTheChoice() async throws {
        let world = PlannerWorld(), me = try world.account()
        let session = session(world)
        let store = try await changedOffline(world, session, me)
        setReading(world, .answers)
        world.put(try await world.record(me, at: 200, .text(.mon, .dinner, "Web")))
        var logouts = 0
        let question = try #require(UnsavedLogout(.live(me, session: session)) { logouts += 1 })
        for _ in 0..<2 {
            await world.time.finish { await question.save() }
            #expect(question.step == .failed)
        }
        #expect(store.conflicts[week] != nil)
        #expect(logouts == 0 && world.publishAttempts == 0)
    }

    /// Issue #351. They count as not saved, whichever way the save ends.
    @Test("The other device's version can't be used here: the cook stays signed in and the change is kept",
          arguments: [true, false], [true, false])
    func blockedIsNotSaved(readOnly: Bool, byItself: Bool) async throws {
        let world = PlannerWorld(), me = try world.account()
        let session = session(world)
        let store = try await changedOffline(world, session, me)
        world.put(readOnly
            ? try await world.record(me, at: 200, .text(.mon, .dinner, "Web")) { $0["schemaVersion"] = .int(2) }
            : try await world.raw(me, at: 200, "[]"))
        setReading(world, .answers)
        var logouts = 0
        let question = try #require(UnsavedLogout(.live(me, session: session)) { logouts += 1 })
        if byItself {
            await world.time.finish { await store.flush() }
            question.recheck()
            #expect(question.step == .ask)
        } else {
            await world.time.finish { await question.save() }
            #expect(question.step == .failed)
        }
        #expect(store.unsaved[week] == .blocked)
        #expect(session.unsent(me.pubkey) == .unsaved)
        #expect(logouts == 0 && world.publishAttempts == 0)
        #expect(world.kept[me.pubkey] != nil)
        // The cook can still choose to delete it.
        question.leave()
        #expect(logouts == 1)
        await world.time.run(30)
        #expect(world.publishAttempts == 0)
    }

    @Test("Only the account that's leaving counts")
    func eachAccountsOwn() async throws {
        let world = PlannerWorld(), a = try world.account(), b = try world.account()
        let session = session(world)
        _ = try await changedOffline(world, session, a)
        _ = session.store(for: b)
        await world.time.run(30)
        #expect(session.unsent(b.pubkey) == .none)
        #expect(session.unsent(a.pubkey) == .unsaved)
        #expect(session.unsavedWeeks(a.pubkey) == 1)
        session.end(b.pubkey)
        setReading(world, .answers)
        session.appDidBecomeActive()
        await world.time.run(until: { world.kept.isEmpty })
        #expect(world.published.map(\.pubkey) == [a.pubkey])
    }

    @Test("A save that finishes while the question is open")
    func finishesByItself() async throws {
        let world = PlannerWorld(), me = try world.account()
        let session = session(world)
        let store = try await changedOffline(world, session, me)
        var logouts = 0
        let question = try #require(UnsavedLogout(.live(me, session: session)) { logouts += 1 })
        #expect(question.waiting == 1)
        setReading(world, .answers)
        await world.time.finish { await store.flush() }
        #expect(question.waiting == 0)
        question.recheck()
        #expect(question.step == .saved)
        #expect(logouts == 0)
    }

    @Test("What's on the phone: none, some, a locked keychain, and a lost key")
    func onThePhone() throws {
        let name = "planner-logout-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        var secrets: [String: String] = [:], isLocked = false
        let keychain = KeychainItems(
            read: { if isLocked { throw KeychainItems.Failure() }; return secrets[$0] },
            write: { secrets[$1] = $0 },
            delete: { secrets[$0] = nil }
        )
        func state() -> PlannerSession.Unsent { MealPlanUnsent.state("a", defaults: defaults, keychain: keychain) }
        #expect(state() == .none)
        let plan = MealPlanSchema.empty(weekId: week, now: 1)
        MealPlanUnsent.save(
            [week: .init(base: plan.json, record: nil, edits: [.weekNotes("n")], sent: [], signerRefused: false, newer: nil)],
            for: "a", defaults: defaults, keychain: keychain
        )
        #expect(state() == .unsaved)
        isLocked = true
        #expect(state() == .unopened)
        isLocked = false
        secrets = [:]
        #expect(state() == .unopened)
    }

    // MARK: - Words

    @Test("The same words as the website")
    func words() {
        func all(_ step: UnsavedLogout.Step) -> [String?] {
            [UnsavedLogout.text(step).replacingOccurrences(of: "\u{2019}", with: "'"),
             UnsavedLogout.saveButton(step), UnsavedLogout.leaveButton(step)]
        }
        #expect(all(.ask) == [
            "Some changes to your meal plan aren't saved yet. Signing out now deletes them from this device.",
            "Save and sign out", "Delete and sign out",
        ])
        #expect(all(.saving) == ["Saving… Keep Zap Cooking open.", nil, "Delete and sign out"])
        #expect(all(.failed) == [
            "Some changes to your meal plan still aren't saved. Try again, or stay signed in and open My Kitchen to see why. Signing out now deletes them from this device.",
            "Try again", "Delete and sign out",
        ])
        #expect(all(.saved) == ["Your changes are saved.", nil, "Sign out"])
        #expect(all(.unopened) == [
            "Some unsaved changes on this device couldn't be opened. Signing out deletes them.", nil, "Delete and sign out",
        ])
    }
}
