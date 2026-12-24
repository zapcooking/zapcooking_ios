import Foundation
import Testing
@testable import wisp

/// #301: a meal changed in two places, and changes made before the app closed.
@MainActor
struct PlannerKeepChangesTests {

    private let week = PlannerWorld.week
    private let monDinner = PlannerSpot.meal(.mon, .dinner)

    private func loaded(_ world: PlannerWorld, _ me: Keypair) async -> PlannerStore {
        let store = world.store(me)
        await world.time.finish { await store.load() }
        return store
    }

    private func last(_ world: PlannerWorld, _ me: Keypair) async throws -> MealPlan {
        let event = try #require(world.published.last)
        return try #require(try await world.plan(event, me))
    }

    private func setSaving(_ world: PlannerWorld, _ saving: FakeRelay.Saving) {
        for relay in world.relays.values { relay.saving = saving }
    }

    private func setReading(_ world: PlannerWorld, _ reading: FakeRelay.Reading) {
        for relay in world.relays.values { relay.reading = reading }
    }

    // MARK: - The same meal on both sides

    /// A week where Monday dinner was changed here and on web, and the save has stopped.
    private func conflicted(_ world: PlannerWorld, _ me: Keypair, webAt: Int = 200) async throws -> PlannerStore {
        world.put(try await world.record(me, at: 100, .text(.mon, .dinner, "Old"), .text(.sun, .lunch, "Roast")))
        let store = await loaded(world, me)
        world.put(try await world.record(
            me, at: webAt, .text(.mon, .dinner, "Web"), .text(.sun, .lunch, "Roast"), .text(.tue, .lunch, "Web lunch")
        ))
        store.edit(week, .text(.mon, .dinner, "Phone"), .text(.wed, .lunch, "Phone lunch"))
        await world.time.run(until: { store.conflicts[week] != nil })
        return store
    }

    @Test("The cook is asked, whichever side was saved last, and every other change is kept",
          arguments: [200, 1_789_500_000], [true, false])
    func asks(webAt: Int, keepsMine: Bool) async throws {
        let world = PlannerWorld(), me = try world.account()
        let store = try await conflicted(world, me, webAt: webAt)
        #expect(store.conflicts[week]?.spots == [monDinner])
        #expect(store.unsaved[week] == .conflict)
        #expect(world.publishAttempts == 0)
        #expect(world.signerRequests == 0)

        await world.time.finish { await (keepsMine ? store.keepMine(week) : store.useOther(week)) }
        let saved = try await last(world, me)
        #expect(saved.text(.mon, .dinner) == (keepsMine ? "Phone" : "Web"))
        #expect(saved.text(.tue, .lunch) == "Web lunch")
        #expect(saved.text(.wed, .lunch) == "Phone lunch")
        #expect(saved.text(.sun, .lunch) == "Roast")
        #expect(try #require(world.published.last).createdAt > webAt)
        #expect(store.weeks[week] == .loaded(saved))
        #expect(store.conflicts.isEmpty && store.unsaved.isEmpty && !store.hasUnsaved)
        #expect(world.kept.isEmpty)
    }

    @Test("Both versions can be looked at, and nothing is saved or edited before the choice")
    func looksAtBoth() async throws {
        let world = PlannerWorld(), me = try world.account()
        let store = try await conflicted(world, me)
        #expect(store.weeks[week]?.plan?.text(.mon, .dinner) == "Phone")
        #expect(store.weeks[week]?.plan?.text(.tue, .lunch) == "Web lunch")
        store.showOther(week, true)
        #expect(store.weeks[week]?.plan?.text(.mon, .dinner) == "Web")
        #expect(store.weeks[week]?.plan?.text(.wed, .lunch) == "Phone lunch")
        #expect(!store.canEdit(week))
        #expect(!store.edit(week, .text(.fri, .dinner, "Chips")))
        await world.time.finish { await store.resume() }
        await world.time.finish { await store.refresh() }
        await world.time.finish { await store.retry(week) }
        await world.time.run(60)
        #expect(world.publishAttempts == 0)
        #expect(store.conflicts[week]?.spots == [monDinner])
        store.showOther(week, false)
        #expect(store.weeks[week]?.plan?.text(.mon, .dinner) == "Phone")
    }

    @Test("The other version, with nothing else changed here, leaves nothing to save")
    func otherVersionOnly() async throws {
        let world = PlannerWorld(), me = try world.account()
        world.put(try await world.record(me, at: 100))
        let store = await loaded(world, me)
        world.put(try await world.record(me, at: 200, .text(.mon, .dinner, "Web")))
        store.edit(week, .text(.mon, .dinner, "Phone"))
        await world.time.run(until: { store.conflicts[week] != nil })
        // Works offline too.
        setReading(world, .down)
        await world.time.finish { await store.useOther(week) }
        #expect(!store.hasUnsaved && store.unsaved.isEmpty)
        #expect(store.weeks[week]?.plan?.text(.mon, .dinner) == "Web")
        #expect(world.publishAttempts == 0)
        #expect(world.kept.isEmpty)
    }

    @Test("A third version after the choice: asked again only if it changed the same meal", arguments: [true, false])
    func changedAgain(sameMeal: Bool) async throws {
        let world = PlannerWorld(), me = try world.account()
        let store = try await conflicted(world, me)
        world.put(try await world.record(
            me, at: 300, .text(.mon, .dinner, sameMeal ? "Web again" : "Web"), .text(.fri, .dinner, "Late")
        ))
        await world.time.finish { await store.keepMine(week) }
        if sameMeal {
            #expect(store.conflicts[week]?.spots == [monDinner])
            #expect(world.publishAttempts == 0)
        } else {
            let saved = try await last(world, me)
            #expect(saved.text(.mon, .dinner) == "Phone")
            #expect(saved.text(.fri, .dinner) == "Late")
        }
    }

    @Test("Changed and changed back here, changed there: that isn't undone by the choice about another meal",
          arguments: [true, false], [true, false])
    func changedBackBesideAConflict(keepsMine: Bool, reopened: Bool) async throws {
        let world = PlannerWorld(), me = try world.account()
        world.put(try await world.record(me, at: 100, .text(.mon, .dinner, "Old"), .text(.tue, .lunch, "Old lunch")))
        var store = await loaded(world, me)
        world.put(try await world.record(me, at: 200, .text(.mon, .dinner, "Web"), .text(.tue, .lunch, "Web lunch")))
        store.edit(week, .text(.tue, .lunch, "Phone lunch"))
        store.edit(week, .text(.tue, .lunch, "Old lunch"))
        store.edit(week, .text(.mon, .dinner, "Phone"))
        await world.time.run(until: { store.conflicts[week] != nil })
        if reopened {
            store = world.store(me)
            await world.time.finish { await store.sendUnsent() }
        }
        #expect(store.conflicts[week]?.spots == [monDinner])
        for other in [true, false] {
            store.showOther(week, other)
            #expect(store.weeks[week]?.plan?.text(.tue, .lunch) == "Web lunch")
        }
        await world.time.finish { await (keepsMine ? store.keepMine(week) : store.useOther(week)) }
        #expect(store.weeks[week]?.plan?.text(.mon, .dinner) == (keepsMine ? "Phone" : "Web"))
        #expect(store.weeks[week]?.plan?.text(.tue, .lunch) == "Web lunch")
        #expect(!store.hasUnsaved)
        #expect(world.publishAttempts == (keepsMine ? 1 : 0))
    }

    @Test("Cleared on one side and changed on the other", arguments: [true, false], [true, false])
    func clearedAndChanged(clearedHere: Bool, keepsMine: Bool) async throws {
        let world = PlannerWorld(), me = try world.account()
        world.put(try await world.record(me, at: 100, .text(.mon, .dinner, "Old")))
        let store = await loaded(world, me)
        world.put(clearedHere
            ? try await world.record(me, at: 200, .text(.mon, .dinner, "Web"))
            : try await world.record(me, at: 200))
        store.edit(week, clearedHere ? .clearSlot(.mon, .dinner) : .text(.mon, .dinner, "Phone"))
        await world.time.run(until: { store.conflicts[week] != nil })
        await world.time.finish { await (keepsMine ? store.keepMine(week) : store.useOther(week)) }
        let expected: String? = keepsMine ? (clearedHere ? nil : "Phone") : (clearedHere ? "Web" : nil)
        #expect(store.weeks[week]?.plan?.text(.mon, .dinner) == expected)
        #expect(world.publishAttempts == (keepsMine ? 1 : 0))
    }

    @Test("Day notes and week notes work the same way")
    func notes() async throws {
        let world = PlannerWorld(), me = try world.account()
        world.put(try await world.record(me, at: 100, .dayNotes(.mon, "a"), .weekNotes("w")))
        let store = await loaded(world, me)
        world.put(try await world.record(me, at: 200, .dayNotes(.mon, "web"), .dayNotes(.tue, "tue"), .weekNotes("web")))
        store.edit(week, .weekNotes("phone"), .dayNotes(.mon, ""), .dayNotes(.wed, "wed"))
        await world.time.run(until: { store.conflicts[week] != nil })
        #expect(store.conflicts[week]?.spots == [.dayNotes(.mon), .weekNotes])
        await world.time.finish { await store.keepMine(week) }
        let saved = try await last(world, me)
        #expect(saved.dayNotes(.mon) == nil)
        #expect(saved.dayNotes(.tue) == "tue")
        #expect(saved.dayNotes(.wed) == "wed")
        #expect(saved.notes == "phone")
    }

    @Test("Another device's change while the cook changed a meal and changed it back")
    func changedBack() async throws {
        let world = PlannerWorld(), me = try world.account()
        world.put(try await world.record(me, at: 100, .text(.mon, .dinner, "Old")))
        let store = await loaded(world, me)
        world.put(try await world.record(me, at: 200, .text(.mon, .dinner, "Web")))
        store.edit(week, .text(.mon, .dinner, "Phone"))
        store.edit(week, .text(.mon, .dinner, "Old"))
        await world.time.run(until: { !store.hasUnsaved })
        #expect(store.weeks[week]?.plan?.text(.mon, .dinner) == "Web")
        #expect(world.publishAttempts == 0)
    }

    @Test("The rules, one meal at a time")
    func rules() {
        func plan(_ text: String?) -> MealPlan {
            let empty = MealPlanSchema.empty(weekId: week, now: 1)
            return text.map { PlannerEdit.text(.mon, .dinner, $0).apply(to: empty) } ?? empty
        }
        func outcome(_ base: String?, _ edits: [PlannerEdit], _ newer: String?, sent: [String?] = []) -> PlannerCombine.Outcome? {
            PlannerCombine.outcomes(base: plan(base), edits: edits, newer: plan(newer), sent: sent.map(plan))[monDinner]
        }
        let soup = PlannerEdit.text(.mon, .dinner, "Soup")
        let fill = PlannerEdit.fillSlot(.mon, .dinner, PlannerMutations.textSlot("Cheffy"))
        #expect(outcome(nil, [soup], nil) == .mine)
        #expect(outcome("Old", [soup], "Old") == .mine)
        #expect(outcome("Old", [soup], "Web") == .ask)
        #expect(outcome("Old", [soup], nil) == .ask)
        #expect(outcome("Old", [soup], " Soup ") == .newer)
        #expect(outcome("Old", [.clearSlot(.mon, .dinner)], nil) == .newer)
        #expect(outcome(nil, [fill], nil) == .mine)
        #expect(outcome(nil, [fill], "Web") == .newer)
        // Replaced by hand after Cheffy filled it, so it's the cook's.
        #expect(outcome(nil, [fill, soup], "Web") == .ask)
        // The version on the relay is this phone's own unconfirmed save.
        #expect(outcome("Old", [.text(.mon, .dinner, "Pie"), soup], "Pie", sent: ["Pie"]) == .mine)
        #expect(outcome("Old", [.text(.mon, .dinner, "Pie"), .text(.mon, .dinner, "Old")], "Pie", sent: ["Pie"]) == .mine)
        #expect(outcome("Old", [.text(.mon, .dinner, "Pie"), soup], "Web", sent: ["Pie"]) == .ask)
    }

    @Test("The same recipe under another title isn't a conflict, but another recipe is")
    func recipes() {
        func recipe(_ a: String, _ title: String) -> MealPlanJSON { .object(PlannerMutations.recipeSlot(a: a, title: title)) }
        #expect(PlannerCombine.same(recipe("30023:a:pie", "Pie"), recipe("30023:a:pie", "Best pie")))
        #expect(!PlannerCombine.same(recipe("30023:a:pie", "Pie"), recipe("30023:b:pie", "Pie")))
        #expect(PlannerCombine.same(nil, .string("  ")))
    }

    // MARK: - Our own save, whose answer never came

    @Test("Changed again after a save that did reach a relay: no question")
    func ownSaveIsntSomebodyElses() async throws {
        let world = PlannerWorld(), me = try world.account()
        world.put(try await world.record(me, at: 100, .text(.mon, .dinner, "Old")))
        let store = await loaded(world, me)
        setSaving(world, .keepsButNeverAnswers)
        store.edit(week, .text(.mon, .dinner, "First"))
        await world.time.run(until: { store.unsaved[week] == .failed })
        setSaving(world, .accepts)
        store.edit(week, .text(.mon, .dinner, "Second"))
        await world.time.run(until: { !store.hasUnsaved || store.conflicts[week] != nil })
        #expect(store.conflicts.isEmpty)
        #expect(try await last(world, me).text(.mon, .dinner) == "Second")
    }

    enum LateSave: CaseIterable { case staysAway, whileChoosing, closedWhileChoosing, afterAFailedSave, builtOnElsewhere }

    /// Relay A stored a save without answering and went away. Then the web saved on B.
    @Test("The phone's own late save doesn't undo the choice, or what another device added",
          arguments: LateSave.allCases, [true, false])
    func ownLateSave(_ late: LateSave, keepsMine: Bool) async throws {
        let a = FakeRelay("wss://a.example", .answers), b = FakeRelay("wss://b.example", .answers)
        let world = PlannerWorld(own: [a, b]), me = try world.account()
        world.put(try await world.record(me, at: 100, .text(.mon, .dinner, "Old"), .text(.sun, .lunch, "Roast")))
        var store = await loaded(world, me)
        a.saving = .keepsButNeverAnswers
        b.saving = .rejects
        store.edit(week, .text(.mon, .dinner, "Phone"))
        await world.time.run(until: { store.unsaved[week] == .failed })
        let own = try #require(world.published.last)
        a.reading = .down
        // The web clears Sunday, adds Tuesday and writes notes.
        world.put(try await world.record(
            me, at: 200, .text(.mon, .dinner, "Web"), .text(.tue, .lunch, "Web lunch"),
            .dayNotes(.wed, "Guests"), .weekNotes("Use up the fennel")
        ), on: [b.url])
        await world.time.finish { await store.flush() }
        #expect(store.conflicts[week]?.spots == [monDinner])

        switch late {
        case .staysAway:
            break
        case .whileChoosing:
            a.reading = .answers
        case .closedWhileChoosing:
            store = world.store(me)
            a.reading = .answers
            await world.time.finish { await store.sendUnsent() }
            #expect(store.conflicts[week]?.spots == [monDinner])
            #expect(store.unsaved[week] == .conflict)
            #expect(store.weeks[week]?.plan?.text(.mon, .dinner) == "Phone")
            #expect(store.weeks[week]?.plan?.text(.tue, .lunch) == "Web lunch")
            store.showOther(week, true)
            #expect(store.weeks[week]?.plan?.text(.mon, .dinner) == "Web")
        case .afterAFailedSave:
            await world.time.finish { await (keepsMine ? store.keepMine(week) : store.useOther(week)) }
            #expect(store.unsaved[week] == .failed)
            store = world.store(me)
            a.reading = .answers
        case .builtOnElsewhere:
            // The web read relay A, and added a meal to what it found there.
            let found = try #require(try await world.plan(own, me))
            let plan = PlannerMutations.stampForPublish(
                PlannerEdit.text(.fri, .dinner, "Late").apply(to: found), now: 0, replacing: own.createdAt
            )
            b.records.append(try await world.raw(me, at: plan.updatedAt, MealPlanSchema.serialize(plan)))
        }
        a.saving = .accepts
        b.saving = .accepts
        await world.time.finish {
            await store.sendUnsent()
            if store.conflicts[week] != nil { await (keepsMine ? store.keepMine(week) : store.useOther(week)) }
        }
        await world.time.run(until: { !store.hasUnsaved })

        let shown = try #require(store.weeks[week]?.plan)
        #expect(shown.text(.mon, .dinner) == (keepsMine ? "Phone" : "Web"))
        #expect(shown.text(.tue, .lunch) == "Web lunch")
        #expect(shown.slot(.sun, .lunch) == nil)
        #expect(shown.dayNotes(.wed) == "Guests")
        #expect(shown.notes == "Use up the fennel")
        #expect(shown.text(.fri, .dinner) == (late == .builtOnElsewhere ? "Late" : nil))
        // And that's what the relays' newest version says.
        let saved = try await last(world, me)
        #expect(PlannerCombine.sameContent(saved, shown))
        #expect(try #require(world.published.last).createdAt > own.createdAt)
    }

    // MARK: - Our own save, hiding a version not read yet (#337)

    /// Relay A stored a save without answering and went away. Meanwhile the web saved on
    /// B, dated just before it, and the phone hasn't read that.
    private func hidden(
        sameMeal: Bool, change: (inout MealPlanJSON.Object) -> Void = { _ in }
    ) async throws -> (world: PlannerWorld, me: Keypair, store: PlannerStore, a: FakeRelay, b: FakeRelay) {
        let a = FakeRelay("wss://a.example", .answers), b = FakeRelay("wss://b.example", .answers)
        let world = PlannerWorld(own: [a, b]), me = try world.account()
        world.put(try await world.record(me, at: 100, .text(.mon, .dinner, "Old"), .text(.sun, .lunch, "Roast")))
        let store = await loaded(world, me)
        a.saving = .keepsButNeverAnswers
        b.saving = .rejects
        store.edit(week, .text(.mon, .dinner, "Phone"))
        await world.time.run(until: { store.unsaved[week] == .failed })
        let own = try #require(world.published.last)
        a.reading = .down
        // The web clears Sunday and adds Tuesday.
        world.put(try await world.record(
            me, at: own.createdAt - 10, .text(.mon, .dinner, sameMeal ? "Web" : "Old"),
            .text(.tue, .lunch, "Web lunch"), change: change
        ), on: [b.url])
        a.saving = .accepts
        b.saving = .accepts
        return (world, me, store, a, b)
    }

    /// Nothing of the web's is lost, and the relays' newest version says the same.
    private func expectBoth(_ world: PlannerWorld, _ me: Keypair, _ store: PlannerStore, monday: String) async throws {
        let shown = try #require(store.weeks[week]?.plan)
        #expect(shown.text(.mon, .dinner) == monday)
        #expect(shown.text(.tue, .lunch) == "Web lunch")
        #expect(shown.slot(.sun, .lunch) == nil)
        #expect(world.published.count == 2)
        #expect(PlannerCombine.sameContent(try await last(world, me), shown))
        #expect(world.published[1].createdAt > world.published[0].createdAt)
        #expect(!store.hasUnsaved && world.kept.isEmpty)
        #expect(world.device[me.pubkey]?[week]?.id == world.published[1].id)
    }

    @Test("The phone's own late save doesn't hide what another device saved before it",
          arguments: [true, false], [true, false])
    func hiddenBeforeReading(sameMeal: Bool, reopened: Bool) async throws {
        for keepsMine in sameMeal ? [true, false] : [true] {
            let (world, me, first, a, _) = try await hidden(sameMeal: sameMeal)
            var store = first
            if reopened { store.end(); store = world.store(me) }
            a.reading = .answers
            await world.time.finish { [store] in await store.sendUnsent() }
            #expect((store.conflicts[week]?.spots ?? []) == (sameMeal ? [monDinner] : []))
            #expect(world.publishAttempts == (sameMeal ? 1 : 2))
            if sameMeal {
                await world.time.finish { [store] in await (keepsMine ? store.keepMine(week) : store.useOther(week)) }
            }
            try await expectBoth(world, me, store, monday: keepsMine ? "Phone" : "Web")
        }
    }

    @Test("The same when the signer refused to open that version first, even if its relay is gone by then",
          arguments: [true, false], [true, false])
    func hiddenAfterSignerRefused(reopened: Bool, relayGone: Bool) async throws {
        for sameMeal in [true, false] {
            let (world, me, first, a, b) = try await hidden(sameMeal: sameMeal)
            var store = first
            world.signerRefuses = true
            await world.time.finish { [store] in await store.sendUnsent() }
            #expect(store.unsaved[week] == .signerRefused)
            a.reading = .answers
            if relayGone { b.reading = .down }
            // Reads both, and may not forget the web's version for the phone's own.
            await world.time.finish { [store] in await store.retry(week) }
            #expect(store.unsaved[week] == .signerRefused)
            if reopened {
                store.end()
                store = world.store(me)
                await world.time.finish { [store] in await store.load() }
            }
            #expect(world.publishAttempts == 1)

            world.signerRefuses = false
            await world.time.finish { [store] in await store.retry(week) }
            #expect((store.conflicts[week]?.spots ?? []) == (sameMeal ? [monDinner] : []))
            if sameMeal { await world.time.finish { [store] in await store.keepMine(week) } }
            try await expectBoth(world, me, store, monday: "Phone")
        }
    }

    /// Issue #351. A version made by a newer app, or one that can't be read.
    @Test("A version that can't be used here isn't replaced, though the phone's own save hides it",
          arguments: [true, false], [true, false])
    func hiddenUnusable(readOnly: Bool, reopened: Bool) async throws {
        let (world, me, first, a, b) = try await hidden(
            sameMeal: true, change: { if readOnly { $0["schemaVersion"] = .int(2) } }
        )
        var store = first
        let own = try #require(world.published.first)
        if !readOnly { world.put(try await world.raw(me, at: own.createdAt - 5, "[]"), on: [b.url]) }
        let web = try #require(b.records.last)
        a.reading = .answers
        await world.time.finish { [store] in await store.sendUnsent() }
        #expect(store.droppedChange == [week])

        if reopened {
            store.end()
            store = world.store(me)
            await world.time.finish { [store] in await store.load() }
            await world.time.run(until: { [store] in store.unsaved[week] == .blocked })
        } else {
            await world.time.finish { [store] in await store.refresh() }
        }
        if readOnly {
            #expect(store.weeks[week]?.plan?.text(.mon, .dinner) == "Web")
        } else {
            #expect(store.weeks[week] == .decryptFailed(MealPlanSchema.malformedMessage))
        }
        #expect(!store.canEdit(week))
        #expect(!store.edit(week, .text(.fri, .dinner, "Late")))
        await world.time.run(30)
        #expect(world.publishAttempts == 1)
        #expect(world.device[me.pubkey]?[week]?.id == web.id)
        #expect(store.unsaved[week] == .blocked && world.kept[me.pubkey] != nil)

        // The web makes it usable again, so the change that was kept can still be saved.
        world.put(try await world.record(
            me, at: own.createdAt + 10, .text(.mon, .dinner, "Web"), .text(.tue, .lunch, "Web lunch")
        ), on: [b.url])
        await world.time.finish { [store] in await store.refresh() }
        #expect(store.conflicts[week]?.spots == [monDinner])
        #expect(store.droppedChange.isEmpty)
        await world.time.finish { [store] in await store.keepMine(week) }
        try await expectBoth(world, me, store, monday: "Phone")
    }

    @Test("Another device's own change isn't undone because an older save here never arrived")
    func deletedElsewhere() async throws {
        let world = PlannerWorld(), me = try world.account()
        world.put(try await world.record(me, at: 100))
        let store = await loaded(world, me)
        setSaving(world, .rejects)
        store.edit(week, .text(.mon, .dinner, "Phone"))
        await world.time.run(until: { store.unsaved[week] == .failed })
        // Takes in the web's Tuesday, which the save that failed didn't have.
        world.put(try await world.record(me, at: world.now + 100, .text(.tue, .lunch, "Web lunch")))
        await world.time.finish { await store.flush() }
        // Then the web deletes it again.
        setSaving(world, .accepts)
        world.put(try await world.record(me, at: world.now + 200))
        await world.time.finish { await store.flush() }
        await world.time.run(until: { !store.hasUnsaved })
        let saved = try await last(world, me)
        #expect(saved.text(.mon, .dinner) == "Phone")
        #expect(saved.slot(.tue, .lunch) == nil)
    }

    @Test("Changed back after such a save: the change back is saved too, even if no relay shows it yet",
          arguments: [true, false])
    func changedBackAfterOwnSave(relayShowsIt: Bool) async throws {
        let world = PlannerWorld(), me = try world.account()
        world.put(try await world.record(me, at: 100, .text(.mon, .dinner, "Old")))
        let store = await loaded(world, me)
        setSaving(world, relayShowsIt ? .keepsButNeverAnswers : .rejects)
        store.edit(week, .text(.mon, .dinner, "Mistake"))
        await world.time.run(until: { store.unsaved[week] == .failed })
        let mistake = try #require(world.published.last)
        setSaving(world, .accepts)
        store.edit(week, .text(.mon, .dinner, "Old"))
        await world.time.run(until: { !store.hasUnsaved })
        #expect(world.published.count == 2)
        #expect(try await last(world, me).text(.mon, .dinner) == "Old")
        #expect(try #require(world.published.last).createdAt > mistake.createdAt)
    }

    // MARK: - Closing the app

    /// Edits a week while offline, and "closes the app": the store is gone, and only
    /// what's on the phone is left.
    private func closedOffline(_ world: PlannerWorld, _ me: Keypair) async throws {
        world.put(try await world.record(me, at: 100, .text(.mon, .dinner, "Old"), .weekNotes("Guests")))
        let store = await loaded(world, me)
        setReading(world, .down)
        store.edit(week, .text(.mon, .dinner, "Phone"))
        store.edit(week, .clearSlot(.tue, .lunch), .dayNotes(.wed, "Early night"))
        #expect(world.kept[me.pubkey] != nil, "kept at once, not after the save delay")
        store.end()
    }

    @Test("Closed offline, reopened offline, then online again")
    func survivesClosing() async throws {
        let world = PlannerWorld(), me = try world.account()
        try await closedOffline(world, me)

        let store = await loaded(world, me)
        #expect(store.weeks[week]?.plan?.text(.mon, .dinner) == "Phone")
        #expect(store.weeks[week]?.plan?.dayNotes(.wed) == "Early night")
        #expect(store.canEdit(week))
        await world.time.run(until: { store.unsaved[week] == .failed })
        let notices = PlannerNotice.all(visible: week, unsaved: store.unsaved, dropped: [], refreshFailed: [])
        #expect(notices.map(\.kind) == [.saveFailed])
        #expect(notices.first?.canRetry == true)
        #expect(world.publishAttempts == 0)

        setReading(world, .answers)
        await world.time.finish { await store.resume() }
        let saved = try await last(world, me)
        #expect(saved.text(.mon, .dinner) == "Phone")
        #expect(saved.dayNotes(.wed) == "Early night")
        #expect(saved.notes == "Guests")
        #expect(world.publishAttempts == 1)
        #expect(world.kept.isEmpty)
        #expect(store.unsaved.isEmpty)
    }

    @Test("After reopening, a newer version is checked for first", arguments: [true, false])
    func newerVersionAfterReopening(sameMeal: Bool) async throws {
        let world = PlannerWorld(), me = try world.account()
        try await closedOffline(world, me)
        setReading(world, .answers)
        world.put(try await world.record(
            me, at: 200, .text(.mon, .dinner, sameMeal ? "Web" : "Old"), .weekNotes("Guests"), .text(.sun, .dinner, "Web pie")
        ))
        let store = await loaded(world, me)
        await world.time.run(until: { store.conflicts[week] != nil || !store.hasUnsaved })
        #expect((store.conflicts[week] != nil) == sameMeal)
        #expect(world.publishAttempts == (sameMeal ? 0 : 1))
        if sameMeal {
            // Closed again without choosing: still there, and still asked.
            store.end()
            let again = await loaded(world, me)
            await world.time.run(until: { again.conflicts[week] != nil })
            #expect(again.conflicts[week]?.spots == [monDinner])
            await world.time.finish { await again.keepMine(week) }
        }
        let saved = try await last(world, me)
        #expect(saved.text(.mon, .dinner) == "Phone")
        #expect(saved.text(.sun, .dinner) == "Web pie")
        #expect(world.kept.isEmpty)
    }

    @Test("Closed while choosing, reopened offline: still asked, with both versions", arguments: [true, false])
    func choiceAfterReopeningOffline(keepsMine: Bool) async throws {
        let world = PlannerWorld(), me = try world.account()
        try await closedOffline(world, me)
        setReading(world, .answers)
        world.put(try await world.record(me, at: 200, .text(.mon, .dinner, "Web"), .text(.sun, .dinner, "Web pie")))
        let first = await loaded(world, me)
        await world.time.run(until: { first.conflicts[week] != nil })
        first.end()

        setReading(world, .down)
        let store = await loaded(world, me)
        #expect(store.conflicts[week]?.spots == [monDinner])
        #expect(store.weeks[week]?.plan?.text(.mon, .dinner) == "Phone")
        store.showOther(week, true)
        #expect(store.weeks[week]?.plan?.text(.mon, .dinner) == "Web")
        #expect(world.publishAttempts == 0)

        setReading(world, .answers)
        await world.time.finish { await (keepsMine ? store.keepMine(week) : store.useOther(week)) }
        await world.time.run(until: { !store.hasUnsaved })
        let saved = try await last(world, me)
        #expect(saved.text(.mon, .dinner) == (keepsMine ? "Phone" : "Web"))
        #expect(saved.text(.sun, .dinner) == "Web pie")
    }

    @Test("Closed between sending a save and its answer: its own save isn't a conflict")
    func closedDuringSave() async throws {
        let world = PlannerWorld(), me = try world.account()
        world.put(try await world.record(me, at: 100, .text(.mon, .dinner, "Old")))
        let store = await loaded(world, me)
        setSaving(world, .keepsButNeverAnswers)
        world.before = { step in if step == .publish { store.end() } }
        store.edit(week, .text(.mon, .dinner, "First"))
        await world.time.run(until: { world.publishAttempts == 1 })
        await world.time.run(10)
        world.before = { _ in }
        // Cancelled here, but it had reached a relay.
        let unsent = try #require(world.kept[me.pubkey].map(MealPlanUnsent.decode)?[week])
        let sent = try #require(unsent.sent.last)
        world.put(try await world.raw(me, at: sent.createdAt, MealPlanSchema.serialize(MealPlan(json: sent.plan))))
        setSaving(world, .accepts)
        let again = await loaded(world, me)
        again.edit(week, .text(.mon, .dinner, "Second"))
        await world.time.run(until: { !again.hasUnsaved || again.conflicts[week] != nil })
        #expect(again.conflicts.isEmpty)
        #expect(try await last(world, me).text(.mon, .dinner) == "Second")
    }

    @Test("A signer that said no isn't asked again just because the app was reopened")
    func signerRefusedSurvives() async throws {
        let world = PlannerWorld(), me = try world.account()
        let store = await loaded(world, me)
        world.signerRefuses = true
        store.edit(week, .text(.mon, .dinner, "Soup"))
        await world.time.run(until: { store.unsaved[week] == .signerRefused })
        store.end()
        let again = await loaded(world, me)
        await world.time.run(60)
        #expect(again.unsaved[week] == .signerRefused)
        #expect(world.signerRequests == 1)
        world.signerRefuses = false
        await world.time.finish { await again.retry(week) }
        #expect(try await last(world, me).text(.mon, .dinner) == "Soup")
    }

    @Test("Relays that refuse, or don't answer, leave the change on the phone", arguments: [true, false])
    func notConfirmed(refuse: Bool) async throws {
        let world = PlannerWorld(), me = try world.account()
        let store = await loaded(world, me)
        setSaving(world, refuse ? .rejects : .keepsButNeverAnswers)
        store.edit(week, .text(.mon, .dinner, "Soup"))
        await world.time.run(until: { store.unsaved[week] == .failed })
        #expect(world.kept[me.pubkey] != nil)
        store.end()
        setSaving(world, .accepts)
        let again = await loaded(world, me)
        await world.time.run(until: { !again.hasUnsaved })
        #expect(again.weeks[week]?.plan?.text(.mon, .dinner) == "Soup")
        #expect(world.kept.isEmpty)
        #expect(world.published.count == (refuse ? 2 : 1), "one that's already there isn't sent twice")
    }

    @Test("What's on the phone can't be read yet: the week can't be edited, and nothing replaces it")
    func cantBeRead() async throws {
        let world = PlannerWorld(), me = try world.account()
        try await closedOffline(world, me)
        let kept = world.kept
        setReading(world, .answers)
        world.keptCantBeRead = true
        let store = await loaded(world, me)
        #expect(store.weeks[week] == .notConfirmed(nil))
        #expect(!store.edit(week, .text(.fri, .dinner, "Chips")))
        #expect(world.kept == kept)
        world.keptCantBeRead = false
        await world.time.finish { await store.retry(week) }
        await world.time.run(until: { !store.hasUnsaved })
        #expect(try await last(world, me).text(.mon, .dinner) == "Phone")
    }

    // MARK: - The app and accounts

    @MainActor final class Connection { var isBack: () -> Void = {} }

    private func session(_ world: PlannerWorld, isOn: Bool = true, connection: Connection? = nil) -> PlannerSession {
        PlannerSession(hooks: .init(
            makeStore: { world.store($0) },
            isSignedIn: { world.signedIn.contains($0) },
            isWatchOnly: { _ in false },
            keepRunning: { {} },
            isOn: { isOn },
            hasUnsent: { world.kept[$0] != nil },
            watchConnection: { connection?.isBack = $0 }
        ))
    }

    @Test("Sent when the app starts, without opening the planner. Not while the planner is off", arguments: [true, false])
    func sentAtStart(isOn: Bool) async throws {
        let world = PlannerWorld(), me = try world.account()
        try await closedOffline(world, me)
        setReading(world, .answers)
        let session = session(world, isOn: isOn)
        session.accountChanged(to: me.pubkey)
        session.sendUnsent(for: me)
        await world.time.run(until: { world.publishAttempts == 1 }, limit: 30)
        await world.time.run(5)
        #expect(world.publishAttempts == (isOn ? 1 : 0))
        #expect(world.kept.isEmpty == isOn)
        #expect((session.active != nil) == isOn)
    }

    @Test("Starting with nothing waiting asks relays for nothing")
    func nothingWaiting() async throws {
        let world = PlannerWorld(), me = try world.account()
        let session = session(world)
        session.sendUnsent(for: me)
        await world.time.run(30)
        #expect(session.active == nil)
        #expect(world.requests.isEmpty)
    }

    @Test("Sent when the connection returns, for both accounts")
    func sentWhenOnlineAgain() async throws {
        let world = PlannerWorld(), a = try world.account(), b = try world.account()
        let connection = Connection()
        let session = session(world, connection: connection)
        let storeA = try #require(session.store(for: a))
        await world.time.finish { await storeA.load() }
        let storeB = world.store(b)
        await world.time.finish { await storeB.load() }
        setReading(world, .down)
        storeA.edit(week, .text(.mon, .dinner, "A's"))
        let second = try #require(session.store(for: b))
        await world.time.run(until: { storeA.unsaved[week] == .failed })
        #expect(second.weeks[week]?.plan?.text(.mon, .dinner) == nil)
        #expect(world.publishAttempts == 0)
        setReading(world, .answers)
        connection.isBack()
        await world.time.run(until: { !storeA.hasUnsaved })
        #expect(world.published.map(\.pubkey) == [a.pubkey])
        #expect(world.kept.isEmpty)
    }

    @Test("Each account's unsent changes stay with it after the app is closed")
    func accountsStayApart() async throws {
        let world = PlannerWorld(), a = try world.account(), b = try world.account()
        try await closedOffline(world, a)
        setReading(world, .answers)
        let session = session(world)
        session.sendUnsent(for: b)
        let storeB = try #require(session.store(for: b))
        await world.time.finish { await storeB.load() }
        await world.time.run(30)
        #expect(storeB.weeks[week]?.plan?.text(.mon, .dinner) == nil)
        #expect(world.publishAttempts == 0)
        #expect(world.kept[a.pubkey] != nil)
        session.accountChanged(to: a.pubkey)
        session.sendUnsent(for: a)
        await world.time.run(until: { world.kept.isEmpty })
        #expect(world.published.map(\.pubkey) == [a.pubkey])
    }

    // MARK: - On the phone

    /// A keychain that can fail.
    @MainActor private final class FakeKeychain {
        var values: [String: String] = [:]
        var fails = false
        var items: KeychainItems {
            KeychainItems(
                read: { [self] in if fails { throw KeychainItems.Failure() }; return values[$0] },
                write: { [self] in if fails { throw KeychainItems.Failure() }; values[$1] = $0 },
                delete: { [self] in values[$0] = nil }
            )
        }
    }

    private func withDefaults(_ body: (UserDefaults) throws -> Void) throws {
        let name = "planner-unsent-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        try body(defaults)
    }

    private func sample() -> [String: MealPlanUnsent.Week] {
        let base = PlannerEdit.text(.mon, .dinner, "Shakshuka").apply(to: MealPlanSchema.empty(weekId: week, now: 1))
        let fill = PlannerEdit.fillSlot(.sat, .snack, ["type": .string("text"), "text": .string("Nuts"), "x": .double(1.5)])
        return [week: .init(
            base: base.json, record: nil,
            edits: [.text(.tue, .lunch, "Salad"), fill, .clearSlot(.mon, .dinner), .dayNotes(.wed, "n"), .weekNotes("")],
            sent: [.init(id: "s", createdAt: 5, plan: base.json)], signerRefused: true,
            newer: .init(record: "{}", plan: base.json)
        )]
    }

    @Test("Stored encrypted, apart per account, and read back as it was")
    func storage() throws {
        try withDefaults { defaults in
            let keychain = FakeKeychain()
            #expect(MealPlanUnsent.save(sample(), for: "a", defaults: defaults, keychain: keychain.items))
            #expect(try MealPlanUnsent.load("a", defaults: defaults, keychain: keychain.items) == sample())
            #expect(try MealPlanUnsent.load("b", defaults: defaults, keychain: keychain.items).isEmpty)
            #expect(MealPlanUnsent.exists("a", defaults: defaults) && !MealPlanUnsent.exists("b", defaults: defaults))
            let stored = try #require(defaults.data(forKey: MealPlanUnsent.key("a")))
            #expect(stored.range(of: Data("Shakshuka".utf8)) == nil)
            #expect(stored.range(of: Data(week.utf8)) == nil)

            // Another account's entry can't be read as this one's, even with its key.
            defaults.set(stored, forKey: MealPlanUnsent.key("b"))
            keychain.values[MealPlanUnsent.keychainAccount("b")] = keychain.values[MealPlanUnsent.keychainAccount("a")]
            #expect(try MealPlanUnsent.load("b", defaults: defaults, keychain: keychain.items).isEmpty)

            MealPlanUnsent.forget("a", defaults: defaults, keychain: keychain.items)
            #expect(!MealPlanUnsent.exists("a", defaults: defaults))
            #expect(keychain.values[MealPlanUnsent.keychainAccount("a")] == nil)
        }
    }

    @Test("A locked keychain is an error, not an empty planner, and nothing is overwritten")
    func lockedKeychain() throws {
        try withDefaults { defaults in
            let keychain = FakeKeychain()
            MealPlanUnsent.save(sample(), for: "a", defaults: defaults, keychain: keychain.items)
            let stored = defaults.data(forKey: MealPlanUnsent.key("a")), key = keychain.values
            keychain.fails = true
            #expect(throws: MealPlanUnsent.Unreadable.self) {
                try MealPlanUnsent.load("a", defaults: defaults, keychain: keychain.items)
            }
            #expect(!MealPlanUnsent.save([week: sample()[week]!], for: "a", defaults: defaults, keychain: keychain.items))
            keychain.fails = false
            #expect(defaults.data(forKey: MealPlanUnsent.key("a")) == stored)
            #expect(keychain.values == key)
        }
    }

    @Test("Logging out removes them")
    func logout() throws {
        let me = try PlannerWorld().account()
        #expect(MealPlanUnsent.save(sample(), for: me.pubkey))
        #expect(try MealPlanUnsent.load(me.pubkey) == sample())
        NostrKey.deleteAccount(pubkey: me.pubkey)
        #expect(!MealPlanUnsent.exists(me.pubkey))
        #expect(try KeychainItems.live.read(MealPlanUnsent.keychainAccount(me.pubkey)) == nil)
    }

    // MARK: - Words

    @Test("The question names what was changed")
    func words() {
        #expect(PlannerText.conflict([monDinner]).hasPrefix("Monday dinner was changed here and somewhere else"))
        #expect(PlannerText.conflict([.weekNotes]).hasPrefix("Week notes were changed"))
        #expect(PlannerText.conflict([monDinner, .dayNotes(.tue)]).contains("somewhere else: Monday dinner, Tuesday notes. "))
        let notices = PlannerNotice.all(
            visible: "2026-W51", unsaved: [week: .conflict], dropped: [], refreshFailed: [],
            conflicts: [week: PlannerConflict(spots: [monDinner])]
        )
        #expect(notices.map(\.kind) == [.conflict])
        #expect(notices.first?.weekLabel == MealPlanWeek.displayRange(week))
        #expect(notices.first?.text == PlannerText.conflict([monDinner]))
    }
}
