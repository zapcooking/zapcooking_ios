import Foundation
import Testing
@testable import wisp

/// Spec PR 3 (U1 to U17), the parts that don't need a screen. The rest is in
/// `PlannerScreenUITests`.
@MainActor
struct PlannerScreenTests {

    private let week = PlannerWorld.week

    // MARK: - Tab

    @Test("U1, U2, U3: which tabs show")
    func tabs() {
        #expect(!FeatureFlags.mealPlannerEnabled)
        #expect(MyKitchenSection.visibleCases().map(\.title) == ["Saved", "Published", "Nourish"])
        let on = MyKitchenSection.visibleCases(nourishEnabled: true, plannerEnabled: true)
        #expect(on.map(\.title) == ["Saved", "Published", "Planner", "Nourish"])
        let watching = MyKitchenSection.visibleCases(nourishEnabled: true, plannerEnabled: true, isWatchOnly: true)
        #expect(watching.map(\.title) == ["Saved", "Published", "Nourish"])
    }

    // MARK: - Today

    @Test("U12: today is marked on the right day and week", arguments: [
        (MealPlanWeek.Day(year: 2026, month: 12, day: 20), "2026-W51", MealPlanDayKey.sun),
        (MealPlanWeek.Day(year: 2026, month: 12, day: 21), "2026-W52", .mon),
        (MealPlanWeek.Day(year: 2027, month: 1, day: 1), "2026-W53", .fri),
    ])
    func today(_ day: MealPlanWeek.Day, _ weekId: String, _ key: MealPlanDayKey) {
        #expect(PlannerText.today(in: weekId, today: day) == key)
        #expect(PlannerText.today(in: "2026-W40", today: day) == nil)
    }

    @Test("Dates under the day names, across a year end")
    func dates() {
        #expect(PlannerText.date(of: .mon, in: "2026-W53") == "Dec 28")
        #expect(PlannerText.date(of: .fri, in: "2026-W53") == "Jan 1")
    }

    // MARK: - Save status

    @Test("U11: a failed save stays, also from another week, until it's saved")
    func saveStatus() async throws {
        let world = PlannerWorld()
        let me = try world.account()
        let store = world.store(me)
        await world.time.finish { await store.load() }
        for relay in world.relays.values { relay.saving = .rejects }
        store.edit(week, .text(.mon, .dinner, "Soup"))
        await world.time.run(until: { store.unsaved[week] == .failed })

        func notices() -> [PlannerNotice] {
            PlannerNotice.all(
                visible: store.currentWeekId, unsaved: store.unsaved, dropped: store.droppedChange,
                refreshFailed: store.refreshFailed
            )
        }
        #expect(notices().map(\.kind) == [.saveFailed])
        #expect(notices().first?.weekLabel == nil)

        await world.time.finish { await store.goToWeek("2026-W51") }
        #expect(notices().map(\.weekId) == [week])
        #expect(notices().first?.weekLabel == MealPlanWeek.displayRange(week))

        for relay in world.relays.values { relay.saving = .accepts }
        await world.time.finish { await store.retry(week) }
        #expect(notices().isEmpty)
        #expect(store.unsaved.isEmpty)
    }

    @Test("Notices: the week on screen comes first, and each kind has its own text")
    func notices() {
        let all = PlannerNotice.all(
            visible: "2026-W51", unsaved: [
                "2026-W51": .signerRefused, "2026-W50": .failed, "2026-W52": .saving, "2026-W49": .blocked, "2026-W47": .blocked,
            ],
            dropped: ["2026-W49"], refreshFailed: ["2026-W48"]
        )
        #expect(all.map(\.weekId) == ["2026-W51", "2026-W49", "2026-W50"])
        #expect(all.map(\.text) == [PlannerText.signerRefused, PlannerText.dropped, PlannerText.saveFailed])
        #expect(all.map(\.canRetry) == [true, false, true])
        let refresh = PlannerNotice.all(visible: "2026-W48", unsaved: [:], dropped: [], refreshFailed: ["2026-W48"])
        #expect(refresh.map(\.kind) == [.refreshFailed])
    }

    @Test("A dropped change is shown until the cook closes it")
    func droppedChange() async throws {
        let world = PlannerWorld()
        let me = try world.account()
        world.put(try await world.record(me, at: 100, .text(.mon, .dinner, "Old")))
        let store = world.store(me)
        await world.time.finish { await store.load() }
        world.put(try await world.record(me, at: 200) { $0["schemaVersion"] = .int(2) })
        store.edit(week, .text(.mon, .lunch, "Salad"))
        await world.time.run(until: { store.unsaved[week] == .blocked })
        #expect(store.droppedChange == [week])
        store.dismissDropped(week)
        #expect(store.droppedChange.isEmpty)
        // The app trying again by itself doesn't bring it back. The change is still kept.
        await world.time.finish { await store.resume() }
        #expect(store.droppedChange.isEmpty)
        #expect(store.unsaved[week] == .blocked)
        // The cook trying again does.
        await world.time.finish { await store.saveAll() }
        #expect(store.droppedChange == [week])
    }

    @Test("U6, U17: a plan that can't be checked stays on screen while trying again")
    func planStaysWhileRetrying() async throws {
        let world = PlannerWorld(defaults: .down)
        let me = try world.account()
        let record = try await world.record(me, at: 100, .setSlot(.mon, .dinner, PlannerMutations.recipeSlot(a: "30023:x:pie", title: "Pie")))
        world.device[me.pubkey] = [week: record]
        let store = world.store(me)
        await world.time.finish { await store.load() }
        let plan = try #require(store.weeks[week]?.plan)
        #expect(plan.slot(.mon, .dinner).flatMap(PlannerRecipe.title) == "Pie")
        #expect(!store.edit(week, .clearSlot(.mon, .dinner)))

        var during: PlannerWeekState?
        let retry = Task { await store.retry(week) }
        await world.time.run(1)
        during = store.weeks[week]
        await world.time.run(until: { false }, limit: 30)
        await retry.value
        #expect(during == .notConfirmed(plan))
        #expect(store.weeks[week] == .notConfirmed(plan))
    }

    @Test("U9, U10: every kind of edit is still there after reopening")
    func reopens() async throws {
        let world = PlannerWorld()
        let me = try world.account()
        let store = world.store(me)
        await world.time.finish { await store.load() }
        let pie = PlannerRecipe(address: "30023:x:pie", title: "Pie")
        store.edit(week, .text(.mon, .dinner, "Soup"))
        store.edit(week, .setSlot(.mon, .dinner, RecipePickerLogic.entry(pie)))
        store.edit(week, .text(.tue, .lunch, "Leftovers"))
        store.edit(week, .dayNotes(.mon, "Early\n\nnight"))
        store.edit(week, .weekNotes("Guests"))
        await world.time.run(until: { !store.hasUnsaved })

        let again = world.store(me)
        await world.time.finish { await again.load() }
        var plan = try #require(again.weeks[week]?.plan)
        #expect(plan.slot(.mon, .dinner) == ["type": .string("recipe"), "a": .string("30023:x:pie"), "title": .string("Pie")])
        #expect(plan.text(.tue, .lunch) == "Leftovers")
        #expect(plan.dayNotes(.mon) == "Early\n\nnight")
        #expect(plan.notes == "Guests")

        again.edit(week, .clearSlot(.mon, .dinner))
        again.edit(week, .dayNotes(.mon, ""))
        again.edit(week, .weekNotes(""))
        await world.time.run(until: { !again.hasUnsaved })
        let last = world.store(me)
        await world.time.finish { await last.load() }
        plan = try #require(last.weeks[week]?.plan)
        #expect(plan.slot(.mon, .dinner) == nil)
        #expect(plan.text(.tue, .lunch) == "Leftovers")
        #expect(plan.dayNotes(.mon) == nil)
        #expect(plan.notes == nil)
    }

    // MARK: - VoiceOver

    @Test("U18: meals are read as one item")
    func spoken() {
        #expect(PlannerText.spoken(.mon, .dinner, "Shakshuka") == "Monday dinner, Shakshuka")
        #expect(PlannerText.spoken(.mon, .dinner, nil) == "Monday dinner, empty")
    }

    @Test("U18: announces problems once, and a save only after a failure")
    func announcements() {
        var announcer = PlannerAnnouncer()
        func say(_ state: PlannerWeekState?, _ unsaved: [String: PlannerUnsaved]) -> String? {
            announcer.update(
                weekId: week, state: state,
                notices: PlannerNotice.all(visible: week, unsaved: unsaved, dropped: [], refreshFailed: []),
                unsaved: unsaved
            )
        }
        let loaded = PlannerWeekState.loaded(MealPlanSchema.empty(weekId: week, now: 1))
        #expect(say(.loading, [:]) == nil)
        #expect(say(.notConfirmed(nil), [:]) == PlannerText.notConfirmed)
        #expect(say(.notConfirmed(nil), [:]) == nil)
        #expect(say(loaded, [:]) == nil)
        #expect(say(loaded, [week: .saving]) == nil)
        #expect(say(loaded, [:]) == nil)
        #expect(say(loaded, [week: .saving]) == nil)
        #expect(say(loaded, [week: .failed]) == PlannerText.saveFailed)
        #expect(say(loaded, [week: .saving]) == nil)
        #expect(say(loaded, [week: .failed]) == PlannerText.saveFailed)
        #expect(say(loaded, [week: .saving]) == nil)
        #expect(say(loaded, [:]) == "Saved")
        #expect(say(loaded, [:]) == nil)
        #expect(say(.decryptFailed("x"), [:]) == PlannerText.locked)
    }

    // MARK: - Text

    @Test("Typed text is saved as typed, apart from the ends", arguments: [
        ("  Soup ", "Soup"), ("One\n\n  two  \nthree\n", "One\n\n  two  \nthree"), ("a\r\nb", "a\nb"), (" \n ", ""),
        ("👨‍👩‍👧 été", "👨‍👩‍👧 été"),
    ])
    func clean(_ typed: String, _ saved: String) { #expect(PlannerText.clean(typed) == saved) }

    // MARK: - Recipe picker

    private func list(_ owner: String, _ addresses: [String]) -> RecipeBookmarkRepository.CookbookList {
        RecipeBookmarkRepository.toModel(NostrEvent(
            id: String(repeating: "1", count: 64), pubkey: owner, kind: RecipeBookmarkRepository.listKind, createdAt: 1,
            tags: [["d", "x"], ["title", "X"], ["t", "zapcooking"]] + addresses.map { ["a", $0] }, content: "", sig: ""
        ))
    }

    @Test("U16: only this account's saved recipes, once each, without hidden ones")
    func savedAddresses() throws {
        let hidden = try #require(HiddenRecipes.coordinates.first)
        let lists = [list("me", ["30023:a:pie", hidden, "30023:a:soup"]), list("other", ["30023:a:cake"]), list("me", ["30023:a:pie", "30023:b:pie"])]
        #expect(RecipePickerLogic.savedAddresses(lists, by: "me") == ["30023:a:pie", "30023:a:soup", "30023:b:pie"])
        #expect(RecipePickerLogic.savedAddresses(lists, by: "new") == [])
    }

    @Test("U14: search, no match, nothing saved and couldn't load are different")
    func pickerContent() {
        let rows = [PlannerRecipe(address: "1", title: "Apple Pie"), PlannerRecipe(address: "2", title: "Crème brûlée")]
        func content(_ rows: [PlannerRecipe], _ query: String = "", loading: Bool = false, known: Bool = true) -> RecipePickerLogic.Content {
            RecipePickerLogic.content(rows, query: query, isLoading: loading, isKnown: known)
        }
        #expect(content(rows) == .rows(rows))
        #expect(content(rows, loading: true, known: false) == .rows(rows))
        #expect(content(rows, " pie ") == .rows([rows[0]]))
        #expect(content(rows, "soup ") == .noMatch("soup"))
        #expect(content([]) == .empty)
        #expect(content([], known: false) == .failed)
        #expect(content([], loading: true, known: false) == .loading)
    }

    @Test("U15: a recipe that can't be found can still be planned, by the last part of its address")
    func missingRecipe() {
        #expect(RecipePickerLogic.titleFallback("30023:abc:lost:pie") == "lost:pie")
        #expect(RecipePickerLogic.titleFallback("odd") == "odd")
        let recipes = RecipeRepository(relays: [])
        #expect(PlannerRecipe.held("30023:abc:pie", in: recipes) == nil)
        let entry = RecipePickerLogic.entry(PlannerRecipe(address: "30023:abc:pie", title: "pie"))
        #expect(entry == ["type": .string("recipe"), "a": .string("30023:abc:pie"), "title": .string("pie")])
    }

    @Test("A load that no relay confirmed isn't proof of no saved recipes")
    func loadConfirmed() async {
        var confirmed = false
        let repo = RecipeBookmarkRepository(env: .init(
            confirmList: { _, _ in .unconfirmed }, cachedList: { _, _ in nil }, cachedLists: { _ in [] },
            persist: { _ in }, sign: { _, _, _, _ in throw CancellationError() }, publish: { _ in },
            readRelays: { _ in [] }, nowMs: { 0 },
            fetchLists: { _, _ in .init(events: [], confirmed: confirmed) }
        ))
        await repo.load(pubkey: "me")
        #expect(repo.hasLoaded)
        #expect(!repo.loadConfirmed)
        confirmed = true
        await repo.load(pubkey: "me")
        #expect(repo.loadConfirmed)
        repo.activate(pubkey: "other")
        #expect(!repo.loadConfirmed)
    }
}
