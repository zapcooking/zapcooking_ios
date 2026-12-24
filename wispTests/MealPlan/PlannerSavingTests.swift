import Foundation
import Testing
@testable import wisp

/// Spec PR 2, saving (S1 to S17) and accounts (A1 to A5).
@MainActor
struct PlannerSavingTests {

    private let week = PlannerWorld.week

    private func loaded(_ world: PlannerWorld, _ me: Keypair) async -> PlannerStore {
        let store = world.store(me)
        await world.time.finish { await store.load() }
        return store
    }

    private func last(_ world: PlannerWorld, _ me: Keypair) async throws -> MealPlan {
        let event = try #require(world.published.last)
        return try #require(try await world.plan(event, me))
    }

    @Test("S1 and S13: keeps what another device changed, and every unknown field")
    func mergesWithNewerVersion() async throws {
        let world = PlannerWorld()
        let me = try world.account()
        world.put(try await world.record(me, at: 100, .text(.mon, .breakfast, "Oats")))
        let store = await loaded(world, me)
        let slot: MealPlanJSON.Object = ["type": .string("text"), "text": .string("Salad"), "slotX": .double(1.5)]
        world.put(try await world.record(me, at: 200, .text(.mon, .breakfast, "Oats"), .setSlot(.mon, .lunch, slot)) {
            $0["planX"] = .object(["n": .null])
            var days = $0["days"]!.objectValue!, monday = days["mon"]!.objectValue!
            monday["dayX"] = .array([.bool(true), .int(1)])
            days["mon"] = .object(monday)
            $0["days"] = .object(days)
        })
        #expect(store.edit(week, .text(.mon, .dinner, "Soup")))
        await world.time.run(until: { !store.hasUnsaved })

        let saved = try await last(world, me)
        #expect(saved.text(.mon, .breakfast) == "Oats")
        #expect(saved.slot(.mon, .lunch) == slot)
        #expect(saved.text(.mon, .dinner) == "Soup")
        #expect(saved.json["planX"] == .object(["n": .null]))
        #expect(saved.day(.mon)?["dayX"] == .array([.bool(true), .int(1)]))
        #expect(store.weeks[week] == .loaded(saved))
        #expect(store.unsaved.isEmpty)
    }

    @Test("S2: both changed the same meal. The rest is in PlannerKeepChangesTests")
    func sameMeal() async throws {
        let world = PlannerWorld()
        let me = try world.account()
        world.put(try await world.record(me, at: 100, .text(.mon, .dinner, "Old")))
        let store = await loaded(world, me)
        world.put(try await world.record(me, at: 200, .text(.mon, .dinner, "Web"), .weekNotes("From web")))
        store.edit(week, .text(.mon, .dinner, "iOS"))
        await world.time.run(until: { store.conflicts[week] != nil })
        #expect(world.published.isEmpty)
        await world.time.finish { await store.keepMine(week) }
        let saved = try await last(world, me)
        #expect(saved.text(.mon, .dinner) == "iOS")
        #expect(saved.notes == "From web")
    }

    @Test("Filling an empty meal never replaces one added elsewhere")
    func fillsOnlyEmptyMeals() async throws {
        let world = PlannerWorld()
        let me = try world.account()
        world.put(try await world.record(me, at: 100, .text(.mon, .dinner, "Mine")))
        let store = await loaded(world, me)
        #expect(!store.edit(week, .fillSlot(.mon, .dinner, PlannerMutations.textSlot("Cheffy"))))
        // One arrives before the save's read, one while the save is signing.
        world.put(try await world.record(me, at: 200, .text(.mon, .dinner, "Mine"), .text(.tue, .dinner, "Web")))
        store.edit(week, MealPlanDayKey.allCases.map { .fillSlot($0, .dinner, PlannerMutations.textSlot("Cheffy")) })
        await world.time.run(until: { !store.hasUnsaved })
        let saved = try await last(world, me)
        #expect(saved.text(.mon, .dinner) == "Mine")
        #expect(saved.text(.tue, .dinner) == "Web")
        #expect(saved.text(.wed, .dinner) == "Cheffy")
        #expect(world.published.count == 1)
    }

    @Test("A fill is checked again when a failed save is retried")
    func fillIsCheckedOnRetry() async throws {
        let world = PlannerWorld()
        let me = try world.account()
        let store = await loaded(world, me)
        for relay in world.relays.values { relay.saving = .rejects }
        store.edit(week, .fillSlot(.tue, .dinner, PlannerMutations.textSlot("Cheffy")),
                   .fillSlot(.wed, .dinner, PlannerMutations.textSlot("Cheffy")))
        await world.time.run(until: { store.unsaved[week] == .failed })
        world.put(try await world.record(me, at: 200, .text(.tue, .dinner, "Web")))
        for relay in world.relays.values { relay.saving = .accepts }
        await world.time.finish { await store.retry(week) }
        let saved = try await last(world, me)
        #expect(saved.text(.tue, .dinner) == "Web")
        #expect(saved.text(.wed, .dinner) == "Cheffy")
    }

    @Test("S3: the newer version can't be edited here", arguments: [true, false])
    func newerVersionCantBeEdited(readOnly: Bool) async throws {
        let world = PlannerWorld()
        let me = try world.account()
        world.put(try await world.record(me, at: 100))
        let store = await loaded(world, me)
        world.put(readOnly
            ? try await world.record(me, at: 200, .text(.tue, .lunch, "Newer")) { $0["schemaVersion"] = .int(2) }
            : try await world.raw(me, at: 200, "[]"))
        store.edit(week, .text(.mon, .dinner, "Soup"))
        await world.time.run(until: { store.unsaved[week] == .blocked })
        await world.time.run(30)
        #expect(world.published.isEmpty)
        #expect(store.droppedChange == [week])
        #expect(world.kept[me.pubkey] != nil, "not saved, so still kept")
        #expect(store.weeks[week]?.canMutate == false)
        if readOnly {
            #expect(store.weeks[week]?.plan?.text(.tue, .lunch) == "Newer")
            #expect(store.weeks[week]?.plan?.text(.mon, .dinner) == nil)
        } else {
            #expect(store.weeks[week] == .decryptFailed(MealPlanSchema.malformedMessage))
        }
    }

    @Test("S4 and S5: nothing is signed until the check is complete", arguments: ["none", "oneQuiet", "noList"])
    func incompleteCheck(problem: String) async throws {
        let world = PlannerWorld()
        let me = try world.account()
        world.put(try await world.record(me, at: 100, .text(.mon, .lunch, "Salad")))
        let store = await loaded(world, me)
        switch problem {
        case "none": for relay in world.relays.values { relay.reading = .down }
        // Enough others answer, but a connected one goes quiet.
        case "oneQuiet": world.relays["wss://relay.nostr.net"]?.reading = .silent
        default: world.writeRelays = nil
        }
        store.edit(week, .text(.mon, .dinner, "Soup"))
        await world.time.run(until: { store.unsaved[week] == .failed })
        await world.time.run(60)
        #expect(store.unsaved[week] == .failed)
        #expect(world.signerRequests == 0)
        #expect(world.published.isEmpty)
        #expect(store.weeks[week]?.plan?.text(.mon, .dinner) == "Soup")

        world.writeRelays = []
        for relay in world.relays.values { relay.reading = .answers }
        await world.time.finish { await store.retry(week) }
        #expect(world.published.count == 1)
        #expect(store.unsaved.isEmpty)
        #expect(try await last(world, me).text(.mon, .dinner) == "Soup")
    }

    // MARK: Silent relays. Same five cases as web's pantry.

    private static let nostrNet = "wss://relay.nostr.net", primal = "wss://relay.primal.net"

    /// A loaded week whose first save stopped for `silent`.
    private func stopped(_ world: PlannerWorld, _ me: Keypair, silent: String) async throws -> PlannerStore {
        world.put(try await world.record(me, at: 100, .text(.mon, .lunch, "Salad")))
        let store = await loaded(world, me)
        world.relays[silent]?.reading = .silent
        store.edit(week, .text(.mon, .dinner, "Soup"))
        await world.time.run(until: { store.unsaved[week] == .failed })
        #expect(world.published.isEmpty)
        return store
    }

    @Test("A silent relay stops a save, and automatic retries and new edits don't skip it")
    func silentRelayStopsSaves() async throws {
        let world = PlannerWorld(), me = try world.account()
        let store = try await stopped(world, me, silent: Self.nostrNet)
        await world.time.finish { await store.resume() }
        await world.time.finish { await store.refresh() }
        store.edit(week, .text(.tue, .dinner, "Rice"))
        await world.time.run(60)
        #expect(store.unsaved[week] == .failed)
        #expect(world.signerRequests == 0)
        #expect(world.published.isEmpty)
    }

    @Test("Still silent after Try again: saves go on without it, until the app restarts")
    func tryAgainSkipsSilentRelay() async throws {
        let world = PlannerWorld(), me = try world.account()
        let store = try await stopped(world, me, silent: Self.nostrNet)
        await world.time.finish { await store.retry(week) }
        #expect(world.published.count == 1)
        store.edit(week, .text(.tue, .dinner, "Rice"))
        await world.time.run(until: { !store.hasUnsaved })
        #expect(world.published.count == 2)
        // Switching accounts and back makes a new store.
        let again = await loaded(world, me)
        again.edit(week, .text(.wed, .dinner, "Pie"))
        await world.time.run(until: { !again.hasUnsaved })
        #expect(world.published.count == 3)
        // The other account hasn't chosen that.
        let other = try world.account(), theirs = await loaded(world, other)
        theirs.edit(week, .text(.mon, .dinner, "Stew"))
        await world.time.run(until: { theirs.unsaved[week] == .failed })
        #expect(world.published.count == 3)
    }

    @Test("Another silent relay stops the save until the next tap")
    func anotherSilentRelay() async throws {
        let world = PlannerWorld(), me = try world.account()
        let store = try await stopped(world, me, silent: Self.nostrNet)
        await world.time.finish { await store.retry(week) }
        world.relays[Self.nostrNet]?.reading = .answers
        world.relays[Self.primal]?.reading = .silent
        store.edit(week, .text(.tue, .dinner, "Rice"))
        await world.time.run(until: { store.unsaved[week] == .failed })
        #expect(world.published.count == 1)
        await world.time.finish { await store.retry(week) }
        #expect(world.published.count == 2)
    }

    @Test("A tap never saves when too few relays answer, and the cook is told about each relay first")
    func tooFewAnswer() async throws {
        let world = PlannerWorld(), me = try world.account()
        let store = try await stopped(world, me, silent: Self.nostrNet)
        world.relays[Self.primal]?.reading = .silent
        world.relays["wss://nos.lol"]?.reading = .silent
        await world.time.finish { await store.retry(week) }
        await world.time.finish { await store.retry(week) }
        #expect(world.published.isEmpty)
        // That try didn't stop for this relay alone, so it takes one more.
        world.relays[Self.primal]?.reading = .answers
        world.relays["wss://nos.lol"]?.reading = .answers
        await world.time.finish { await store.retry(week) }
        #expect(world.published.isEmpty)
        await world.time.finish { await store.retry(week) }
        #expect(world.published.count == 1)
    }

    @Test("A version that was seen still counts after its relay goes silent", arguments: ["newer", "locked", "read-only"])
    func seenVersionStillCounts(kind: String) async throws {
        let world = PlannerWorld(), me = try world.account()
        world.put(try await world.record(me, at: 100))
        let store = await loaded(world, me)
        let newer = switch kind {
        case "newer": try await world.record(me, at: 200, .text(.tue, .lunch, "Web"))
        case "locked": try await world.raw(me, at: 200, "[]")
        default: try await world.record(me, at: 200) { $0["schemaVersion"] = .int(2) }
        }
        world.put(newer, on: [Self.nostrNet])
        // It sends that version, then stalls, so the save stops.
        world.relays[Self.nostrNet]?.reading = .stalls
        store.edit(week, .text(.mon, .dinner, "Soup"))
        await world.time.run(until: { store.unsaved[week] == .failed })
        #expect(world.published.isEmpty)
        world.relays[Self.nostrNet]?.reading = .silent
        await world.time.finish { await store.retry(week) }
        if kind == "newer" {
            let saved = try await last(world, me)
            #expect(saved.text(.tue, .lunch) == "Web")
            #expect(saved.text(.mon, .dinner) == "Soup")
        } else {
            #expect(world.published.isEmpty)
            #expect(store.droppedChange == [week])
        }
    }

    @Test("A week only the device has: a silent relay can be skipped there too")
    func silentRelayWithDeviceCopy() async throws {
        let world = PlannerWorld(), me = try world.account()
        let copy = try await world.record(me, at: 100, .text(.tue, .lunch, "Kept"))
        world.device[me.pubkey] = [week: copy]
        let store = await loaded(world, me)
        world.relays[Self.nostrNet]?.reading = .silent
        store.edit(week, .text(.mon, .dinner, "Soup"))
        await world.time.run(until: { store.unsaved[week] == .failed })
        await world.time.finish { await store.retry(week) }
        #expect(try await last(world, me).text(.tue, .lunch) == "Kept")
    }

    @Test("One of the cook's relays is down: the others are enough to save")
    func oneRelayDown() async throws {
        let world = PlannerWorld()
        world.relays["wss://relay.nostr.net"]?.reading = .down
        let me = try world.account()
        world.put(try await world.record(me, at: 100))
        let store = await loaded(world, me)
        store.edit(week, .text(.mon, .dinner, "Soup"))
        await world.time.run(until: { !store.hasUnsaved })
        #expect(world.published.count == 1)
    }

    @Test("S6 and S7: the new version is always dated later", arguments: [
        (1_789_000_000, 1_789_000_000), (1_789_000_900, 1_789_000_900), (1_789_000_900, 100), (100, 1_789_000_900),
    ])
    func datedLater(createdAt: Int, updatedAt: Int) async throws {
        let world = PlannerWorld()
        let me = try world.account()
        world.put(try await world.record(me, at: createdAt, updatedAt: updatedAt, .text(.mon, .lunch, "Salad")))
        let store = await loaded(world, me)
        store.edit(week, .text(.mon, .dinner, "Soup"))
        await world.time.run(until: { !store.hasUnsaved })
        let event = try #require(world.published.last)
        #expect(event.createdAt > max(createdAt, updatedAt))
        #expect(event.createdAt >= world.now)
        #expect(try await last(world, me).updatedAt == event.createdAt)

        store.edit(week, .text(.mon, .dinner, "Rice"))
        await world.time.run(until: { !store.hasUnsaved })
        #expect(try #require(world.published.last).createdAt > event.createdAt)
    }

    @Test("S8: no relay accepts it")
    func everyRelayRejects() async throws {
        let world = PlannerWorld()
        for relay in world.relays.values { relay.saving = .rejects }
        let me = try world.account()
        let store = await loaded(world, me)
        store.edit(week, .text(.mon, .dinner, "Soup"))
        await world.time.run(until: { store.unsaved[week] == .failed })
        await world.time.run(120)
        #expect(store.unsaved[week] == .failed)
        #expect(store.weeks[week]?.plan?.text(.mon, .dinner) == "Soup")
        #expect(world.published.count == 1, "no retry loop")
        #expect(world.device[me.pubkey] == nil, "not kept on the device until a relay has it")
    }

    @Test("S9: one relay is enough")
    func oneRelayAccepts() async throws {
        let world = PlannerWorld()
        for relay in world.relays.values where relay.url != "wss://nos.lol" { relay.saving = .rejects }
        let me = try world.account()
        let store = await loaded(world, me)
        store.edit(week, .text(.mon, .dinner, "Soup"))
        await world.time.run(until: { !store.hasUnsaved })
        #expect(store.unsaved.isEmpty)
        #expect(world.device[me.pubkey]?[week]?.id == world.published.last?.id)
    }

    @Test("S10: a relay kept it, but its answer never came")
    func lostAnswer() async throws {
        let world = PlannerWorld()
        for relay in world.relays.values { relay.saving = .keepsButNeverAnswers }
        let me = try world.account()
        let store = await loaded(world, me)
        store.edit(week, .text(.mon, .dinner, "Soup"))
        await world.time.run(until: { store.unsaved[week] == .failed })
        await world.time.finish { await store.retry(week) }
        #expect(store.unsaved.isEmpty)
        #expect(world.published.count == 1, "it's already there")
        #expect(store.weeks[week]?.plan?.text(.mon, .dinner) == "Soup")
    }

    /// #294: a save can outlast a switch, so its requests say whose they are.
    @Test func requestsBelongToTheStoresAccount() async throws {
        let world = PlannerWorld(), me = try world.account()
        let store = await loaded(world, me)
        let loads = world.requestAccounts.count
        store.edit(week, .text(.mon, .dinner, "Soup"))
        await world.time.run(until: { !store.hasUnsaved })
        #expect(loads > 0 && world.requestAccounts.count > loads)
        #expect(world.requestAccounts.allSatisfy { $0 == me.pubkey })
    }

    @Test("S11: an edit during a save stays on screen and is saved next",
          arguments: [PlannerWorld.Step.encrypt, .sign, .publish])
    func editDuringSave(step: PlannerWorld.Step) async throws {
        let world = PlannerWorld()
        let me = try world.account()
        let store = await loaded(world, me)
        let week = week
        var edited = false
        world.before = { current in
            guard current == step, !edited else { return }
            edited = true
            store.edit(week, .text(.tue, .dinner, "Second"))
            // Longer than the save delay.
            try? await world.time.sleep(5)
        }
        store.edit(week, .text(.mon, .dinner, "First"))
        await world.time.run(until: { world.published.count == 1 && edited })
        #expect(store.weeks[week]?.plan?.text(.tue, .dinner) == "Second")
        await world.time.run(until: { !store.hasUnsaved })
        #expect(world.published.count == 2)
        let saved = try await last(world, me)
        #expect(saved.text(.mon, .dinner) == "First")
        #expect(saved.text(.tue, .dinner) == "Second")
        #expect(store.weeks[week] == .loaded(saved))
    }

    @Test("S12: five quick edits are one save")
    func oneSaveForQuickEdits() async throws {
        let world = PlannerWorld()
        let me = try world.account()
        let store = await loaded(world, me)
        for (i, day) in MealPlanDayKey.allCases.prefix(5).enumerated() {
            store.edit(week, .text(day, .dinner, "Meal \(i)"))
            await world.time.run(0.4)
        }
        #expect(world.published.isEmpty)
        await world.time.run(until: { !store.hasUnsaved })
        await world.time.run(30)
        #expect(world.published.count == 1)
        #expect(try await last(world, me).text(.fri, .dinner) == "Meal 4")
    }

    @Test("S14: relays only ever see the week")
    func onlyTheWeekIsPublic() async throws {
        let world = PlannerWorld()
        let me = try world.account()
        let store = await loaded(world, me)
        store.edit(week, .setSlot(.mon, .dinner, PlannerMutations.recipeSlot(a: "30023:abc:shakshuka", title: "Shakshuka")))
        await world.time.run(until: { !store.hasUnsaved })
        let event = try #require(world.published.last)
        #expect(event.tags == [["d", "mealplan-2026-W50"], ["client", "Zap Cooking"]])
        #expect(!event.toJSON().lowercased().contains("shakshuka"))
        #expect(event.hasValidSignature())
    }

    @Test("S17: after the signer refuses, it isn't asked again until the cook acts")
    func signerRefuses() async throws {
        let world = PlannerWorld()
        let me = try world.account()
        let store = await loaded(world, me)
        world.signerRefuses = true
        store.edit(week, .text(.mon, .dinner, "Soup"))
        await world.time.run(until: { store.unsaved[week] == .signerRefused })
        await world.time.finish { await store.resume() }
        await world.time.finish { await store.refresh() }
        await world.time.run(60)
        #expect(world.signerRequests == 1)
        #expect(store.weeks[week]?.plan?.text(.mon, .dinner) == "Soup")
        await world.time.finish { await store.retry(week) }
        #expect(world.signerRequests == 2)
        world.signerRefuses = false
        store.edit(week, .text(.tue, .dinner, "Rice"))
        await world.time.run(until: { !store.hasUnsaved })
        let saved = try await last(world, me)
        #expect(saved.text(.mon, .dinner) == "Soup")
        #expect(saved.text(.tue, .dinner) == "Rice")
    }

    @Test("The signer refuses to open a newer version: the edit waits, nothing is sent")
    func signerRefusesNewerVersion() async throws {
        let world = PlannerWorld()
        let me = try world.account()
        world.put(try await world.record(me, at: 100))
        let store = await loaded(world, me)
        world.put(try await world.record(me, at: 200, .text(.tue, .dinner, "Web")))
        world.signerRefuses = true
        store.edit(week, .text(.mon, .dinner, "Soup"))
        await world.time.run(until: { store.unsaved[week] == .signerRefused })
        #expect(world.published.isEmpty)
        #expect(store.hasUnsaved)
        world.signerRefuses = false
        await world.time.finish { await store.retry(week) }
        let saved = try await last(world, me)
        #expect(saved.text(.tue, .dinner) == "Web")
        #expect(saved.text(.mon, .dinner) == "Soup")
    }

    @Test("A refresh saves pending changes first")
    func refreshSavesFirst() async throws {
        let world = PlannerWorld()
        let me = try world.account()
        let store = await loaded(world, me)
        store.edit(week, .text(.mon, .dinner, "Soup"))
        await world.time.finish { await store.refresh() }
        #expect(world.published.count == 1)
        #expect(store.weeks[week]?.plan?.text(.mon, .dinner) == "Soup")
    }

    // MARK: - The app and accounts

    private func session(_ world: PlannerWorld, watchOnly: Set<String> = [], background: Counter? = nil) -> PlannerSession {
        PlannerSession(hooks: .init(
            makeStore: { world.store($0) },
            isSignedIn: { world.signedIn.contains($0) },
            isWatchOnly: { watchOnly.contains($0.pubkey) },
            keepRunning: { background?.started += 1; return { background?.ended += 1 } }
        ))
    }

    @MainActor final class Counter { var started = 0, ended = 0 }

    @Test("S15: leaving the screen doesn't stop a save, and coming back finds the same planner")
    func leavingTheScreen() async throws {
        let world = PlannerWorld(), me = try world.account()
        let session = session(world)
        do {
            let store = try #require(session.store(for: me))
            await world.time.finish { await store.load() }
            store.edit(week, .text(.mon, .dinner, "Soup"))
        }
        await world.time.run(until: { !world.published.isEmpty })
        #expect(world.published.count == 1)
        #expect(session.store(for: me)?.weeks[week]?.plan?.text(.mon, .dinner) == "Soup")
    }

    @Test("S16: going to the background saves at once, inside a background task")
    func background() async throws {
        let world = PlannerWorld(), me = try world.account()
        let counter = Counter()
        let session = session(world, background: counter)
        let store = try #require(session.store(for: me))
        await world.time.finish { await store.load() }
        session.appDidEnterBackground()
        #expect(counter.started == 0, "nothing to save")
        store.edit(week, .text(.mon, .dinner, "Soup"))
        let edited = world.time.time
        session.appDidEnterBackground()
        #expect(counter.started == 1)
        await world.time.run(until: { !world.published.isEmpty })
        #expect(world.time.time - edited < PlannerStore.saveDelay)
        await world.time.run(until: { counter.ended == 1 })
        #expect(counter.ended == 1)
        #expect(!store.hasUnsaved)
    }

    @Test("Back in the app: a failed save is tried again")
    func foreground() async throws {
        let world = PlannerWorld(), me = try world.account()
        let session = session(world)
        let store = try #require(session.store(for: me))
        await world.time.finish { await store.load() }
        for relay in world.relays.values { relay.saving = .rejects }
        store.edit(week, .text(.mon, .dinner, "Soup"))
        await world.time.run(until: { store.unsaved[week] == .failed })
        for relay in world.relays.values { relay.saving = .accepts }
        session.appDidBecomeActive()
        await world.time.run(until: { !store.hasUnsaved })
        #expect(!store.hasUnsaved)
    }

    enum Moment: CaseIterable { case beforeSaving, checking, encrypting, signing, publishing }

    @Test("A1 and A2: an edit on A is saved by A, whenever the switch comes", arguments: Moment.allCases)
    func switchDuringSave(moment: Moment) async throws {
        let world = PlannerWorld(), a = try world.account(), b = try world.account()
        let mine = try await world.record(b, at: 100, .text(.mon, .dinner, "B's"))
        world.put(mine)
        let session = session(world)
        let storeA = try #require(session.store(for: a))
        await world.time.finish { await storeA.load() }
        var storeB: PlannerStore?
        func switchToB() { if storeB == nil { storeB = session.store(for: b) } }
        world.before = { step in
            switch (step, moment) {
            case (.encrypt, .encrypting), (.sign, .signing), (.publish, .publishing): switchToB()
            default: break
            }
        }
        storeA.edit(week, .text(.mon, .dinner, "A's"))
        if moment == .checking {
            for relay in world.relays.values { relay.reading = .answersAfter(1) }
            await world.time.run(2.5)
        }
        if moment == .beforeSaving || moment == .checking {
            #expect(world.published.isEmpty)
            switchToB()
        }
        await world.time.run(until: { !storeA.hasUnsaved })
        let second = try #require(storeB)
        await world.time.finish { await second.load() }
        await world.time.run(30)

        #expect(world.published.count == 1)
        #expect(world.published.allSatisfy { $0.pubkey == a.pubkey && $0.hasValidSignature() })
        #expect(try await last(world, a).text(.mon, .dinner) == "A's")
        #expect(second.weeks[week]?.plan?.text(.mon, .dinner) == "B's")
        #expect(world.device[b.pubkey]?[week]?.id == mine.id)
        #expect(session.active === second)
        #expect(session.parked.isEmpty)
    }

    @Test("A save that fails after a switch is still there after switching back")
    func failedSaveSurvivesTheSwitch() async throws {
        let world = PlannerWorld(), a = try world.account(), b = try world.account()
        let session = session(world)
        let store = try #require(session.store(for: a))
        await world.time.finish { await store.load() }
        for relay in world.relays.values { relay.saving = .rejects }
        store.edit(week, .text(.mon, .dinner, "A's"))
        _ = session.store(for: b)
        await world.time.run(until: { store.unsaved[week] == .failed })
        #expect(session.store(for: a) === store)
        #expect(store.weeks[week]?.plan?.text(.mon, .dinner) == "A's")
    }

    @Test("A3: signing out cancels what isn't sent, and leaves nothing on the device", arguments: Moment.allCases)
    func signOut(moment: Moment) async throws {
        let world = PlannerWorld(), a = try world.account(), b = try world.account()
        world.put(try await world.record(a, at: 100))
        let session = session(world)
        let store = try #require(session.store(for: a))
        await world.time.finish { await store.load() }
        var out = false
        func signOut() {
            guard !out else { return }
            out = true
            // The order `MainView` does it in: remove the account, then switch.
            world.signedIn.remove(a.pubkey)
            world.device[a.pubkey] = nil
            world.kept[a.pubkey] = nil
            _ = session.store(for: b)
        }
        world.before = { step in
            switch (step, moment) {
            case (.encrypt, .encrypting), (.sign, .signing), (.publish, .publishing): signOut()
            default: break
            }
        }
        store.edit(week, .text(.mon, .dinner, "A's"))
        if moment == .checking {
            for relay in world.relays.values { relay.reading = .answersAfter(1) }
            await world.time.run(2.5)
        }
        if moment == .beforeSaving || moment == .checking { signOut() }
        await world.time.run(60)
        #expect(out)
        // One that had started can't be called back. Nothing starts after sign-out.
        #expect(world.publishAttempts == (moment == .publishing ? 1 : 0))
        #expect(world.published.isEmpty)
        #expect(world.device[a.pubkey] == nil)
        #expect(world.kept[a.pubkey] == nil)
        #expect(session.parked.isEmpty)
        #expect(!store.hasUnsaved)
    }

    @Test("A4: A's load finishing late changes nothing for B")
    func lateLoad() async throws {
        let world = PlannerWorld(), a = try world.account(), b = try world.account()
        world.put(try await world.record(a, at: 100, .text(.mon, .dinner, "A's")))
        for relay in world.relays.values { relay.reading = .answersAfter(3) }
        let session = session(world)
        let storeA = try #require(session.store(for: a))
        let load = Task { await storeA.load() }
        await world.time.run(1)
        for relay in world.relays.values { relay.reading = .answers }
        let storeB = try #require(session.store(for: b))
        await world.time.finish { await storeB.load() }
        let before = storeB.weeks
        await world.time.run(30)
        await load.value
        #expect(storeB.weeks == before)
        #expect(storeB.weeks[week]?.plan?.text(.mon, .dinner) == nil)
        #expect(world.device[b.pubkey] == nil)
    }

    @Test("A5: a watch-only account reads and saves nothing")
    func watchOnly() async throws {
        let world = PlannerWorld(), a = try world.account(), b = try world.account()
        let session = session(world, watchOnly: [b.pubkey])
        _ = session.store(for: a)
        #expect(session.store(for: b) == nil)
        #expect(session.active == nil)
        session.appDidBecomeActive()
        session.appDidEnterBackground()
        await world.time.run(30)
        #expect(world.requests.isEmpty)
        #expect(world.published.isEmpty)
    }

    @Test("Until a screen asks for the planner, account and scene changes do nothing")
    func dormant() async throws {
        let world = PlannerWorld(), a = try world.account()
        let session = session(world)
        session.accountChanged(to: a.pubkey)
        session.appDidBecomeActive()
        session.appDidEnterBackground()
        session.accountChanged(to: nil)
        await world.time.run(30)
        #expect(session.active == nil)
        #expect(world.requests.isEmpty)
    }
}
