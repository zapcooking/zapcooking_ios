import Foundation
import Testing
@testable import wisp

/// Port of Android `PlannerLogicTest`, less the Cheffy and save-timer cases,
/// which belong to later PRs.
struct PlannerLogicTests {

    private let w28 = "2026-W28", w29 = "2026-W29", w30 = "2026-W30", w31 = "2026-W31"

    private func event(_ weekId: String, createdAt: Int = 1, id: String = "ee", kind: Int = MealPlanEvents.kind) -> NostrEvent {
        NostrEvent(id: String(repeating: id, count: 32), pubkey: String(repeating: "ab", count: 32), kind: kind,
                   createdAt: createdAt, tags: MealPlanEvents.tags(for: weekId), content: "ciphertext",
                   sig: String(repeating: "0", count: 128))
    }

    private func plan(createdAt: Int = 50, updatedAt: Int, extra: MealPlanJSON.Object = [:]) -> MealPlan {
        var json = MealPlanSchema.empty(weekId: w29).json
        json["createdAt"] = .int(Int64(createdAt))
        json["updatedAt"] = .int(Int64(updatedAt))
        return MealPlan(json: json.merging(extra) { $1 })
    }

    // MARK: - Fetching

    @Test func neighborhoodIsVisiblePlusBothNeighbors() {
        #expect(PlannerLogic.neighborhood(of: w29) == [w29, w28, w30])
        #expect(PlannerLogic.neighborhood(of: "garbage").filter(MealPlanWeek.isValid).isEmpty)
    }

    @Test func fetchTargetsSkipLoadedUnlessForced() {
        let loaded: Set = [w28, w29, w30]
        #expect(PlannerLogic.fetchTargets([w28, w29, w30], loaded: loaded, dirty: [], force: false) == [])
        #expect(PlannerLogic.fetchTargets([w29, w30, w31, "junk"], loaded: loaded, dirty: [], force: false) == [w31])
        #expect(PlannerLogic.fetchTargets([w28, w29, w30], loaded: loaded, dirty: [], force: true) == [w28, w29, w30])
    }

    @Test func fetchTargetsSkipWeeksWithUnsavedEditsEvenWhenForced() {
        #expect(PlannerLogic.fetchTargets([w30, w31], loaded: [w28, w29, w30], dirty: [w30], force: false) == [w31])
        #expect(PlannerLogic.fetchTargets([w28, w29, w30], loaded: [], dirty: [w29], force: true) == [w28, w30])
    }

    @Test func supersedesFollowsNip01() {
        #expect(PlannerLogic.supersedes(createdAt: 200, id: "ff", overCreatedAt: 100, id: "00"))
        #expect(!PlannerLogic.supersedes(createdAt: 100, id: "00", overCreatedAt: 200, id: "ff"))
        #expect(PlannerLogic.supersedes(createdAt: 100, id: "0a", overCreatedAt: 100, id: "0b"))
        #expect(!PlannerLogic.supersedes(createdAt: 100, id: "0b", overCreatedAt: 100, id: "0a"))
        #expect(!PlannerLogic.supersedes(createdAt: 100, id: "0a", overCreatedAt: 100, id: "0a"))
    }

    @Test func newestPerWeekKeepsTheVersionRelaysKeep() {
        let events = [
            event(w29, createdAt: 100, id: "cc"), event(w29, createdAt: 200, id: "bb"),
            event(w29, createdAt: 200, id: "aa"), event(w30, createdAt: 150, id: "dd"),
            event(w31, kind: 1),
        ]
        for ordering in [events, events.reversed()] {
            let newest = PlannerLogic.newestPerWeek(ordering)
            #expect(Set(newest.keys) == [w29, w30])
            #expect(newest[w29]?.id == String(repeating: "aa", count: 32))
            #expect(newest[w30]?.id == String(repeating: "dd", count: 32))
        }
    }

    // MARK: - Week states

    @Test func onlyAConfirmedAbsenceIsAnEmptyWeek() {
        let empty = PlannerLogic.weekState(w29, .absent)
        guard case .empty(let blank) = empty else { Issue.record("expected empty"); return }
        #expect(blank.week == w29)
        #expect(empty.canMutate)

        let failed = PlannerLogic.weekState(w29, .decryptFailed("denied"))
        #expect(failed == .decryptFailed("denied"))
        #expect(!failed.canMutate)
        #expect(failed.plan == nil)

        let found = plan(updatedAt: 1)
        #expect(PlannerLogic.weekState(w29, .notConfirmed(nil)) == .notConfirmed(nil))
        #expect(!PlannerLogic.weekState(w29, .notConfirmed(nil)).canMutate)
        #expect(!PlannerLogic.weekState(w29, .notConfirmed(found)).canMutate)
        #expect(PlannerLogic.weekState(w29, .notConfirmed(found)).plan == found)

        #expect(!PlannerWeekState.loading.canMutate)
        #expect(PlannerLogic.weekState(w29, .found(plan(updatedAt: 1), event(w29))).canMutate)
        let newer = plan(updatedAt: 1, extra: ["schemaVersion": .int(2)])
        let readOnly = PlannerLogic.weekState(w29, .found(newer, event(w29)))
        #expect(!readOnly.canMutate)
        #expect(readOnly.plan == newer)
    }

    // MARK: - Edits

    @Test func editsKeepUnknownFieldsAtEveryLevel() throws {
        var plan = plan(updatedAt: 1, extra: [
            "futureFeature": .object(["some": .string("data")]),
            "days": .object(["mon": .object([
                "prepStyle": .string("batch"),
                "slots": .object(["lunch": .object(
                    PlannerMutations.textSlot("Soup").merging(["servings": .int(2)]) { $1 }
                )]),
            ])]),
        ])
        plan = PlannerMutations.setSlot(plan, .mon, .dinner, to: PlannerMutations.textSlot("Tacos"))
        plan = PlannerMutations.setSlot(plan, .mon, .breakfast, to: PlannerMutations.recipeSlot(a: "30023:abc:oats", title: "Oats"))
        plan = PlannerMutations.setDayNotes(plan, .mon, to: "prep ahead")
        plan = PlannerMutations.setWeekNotes(plan, to: "busy week")
        plan = PlannerMutations.clearSlot(plan, .mon, .breakfast)
        plan = PlannerMutations.stampForPublish(plan, now: 9, replacing: 0)

        guard case .ok(let saved) = try MealPlanSchema.parse(MealPlanSchema.serialize(plan), weekId: w29) else {
            Issue.record("expected a plan"); return
        }
        #expect(saved == plan)
        #expect(saved.slot(.mon, .dinner) == ["type": .string("text"), "text": .string("Tacos")])
        #expect(saved.slot(.mon, .breakfast) == nil)
        #expect(saved.slot(.mon, .lunch)?["servings"] == .int(2))
        #expect(saved.dayNotes(.mon) == "prep ahead")
        #expect(saved.day(.mon)?["prepStyle"] == .string("batch"))
        #expect(saved.notes == "busy week")
        #expect(saved.json["futureFeature"] == .object(["some": .string("data")]))
    }

    @Test func clearingTheLastSlotAndNotesRemovesTheKeys() {
        var plan = PlannerMutations.setSlot(plan(updatedAt: 1), .sun, .snack, to: PlannerMutations.textSlot("Fruit"))
        plan = PlannerMutations.setDayNotes(plan, .sun, to: "x")
        plan = PlannerMutations.setWeekNotes(plan, to: "y")
        plan = PlannerMutations.clearSlot(plan, .sun, .snack)
        plan = PlannerMutations.setDayNotes(plan, .sun, to: "")
        plan = PlannerMutations.setWeekNotes(plan, to: "")
        #expect(plan.day(.sun) == [:])
        #expect(plan.json["notes"] == nil)
    }

    @Test func recipeSlotOmitsAMissingTitle() {
        #expect(PlannerMutations.recipeSlot(a: "30023:a:b") == ["type": .string("recipe"), "a": .string("30023:a:b")])
    }

    @Test func anEditAppliedTwiceGivesTheSamePlan() {
        let base = PlannerMutations.setSlot(plan(updatedAt: 1), .mon, .lunch, to: PlannerMutations.textSlot("Soup"))
        let edits: [PlannerEdit] = [
            .setSlot(.mon, .dinner, PlannerMutations.textSlot("Tacos")), .clearSlot(.mon, .lunch),
            .clearSlot(.fri, .snack), .dayNotes(.tue, "x"), .dayNotes(.mon, ""), .weekNotes("y"), .weekNotes(""),
        ]
        for edit in edits {
            let once = edit.apply(to: base)
            #expect(edit.apply(to: once) == once, "\(edit)")
        }
        let all = edits.reduce(base) { $1.apply(to: $0) }
        #expect(all.slot(.mon, .dinner) == PlannerMutations.textSlot("Tacos"))
        #expect(all.slot(.mon, .lunch) == nil)
        #expect(all.dayNotes(.tue) == "x")
        #expect(all.notes == nil)
        #expect(edits.reduce(all) { $1.apply(to: $0) } == all)
    }

    // MARK: - Save stamp

    @Test func everySaveIsDatedAfterTheVersionItReplaces() {
        let plan = plan(createdAt: 50, updatedAt: 100)
        #expect(PlannerMutations.stampForPublish(plan, now: 200, replacing: 100).updatedAt == 200)
        #expect(PlannerMutations.stampForPublish(plan, now: 100, replacing: 100).updatedAt == 101)
        #expect(PlannerMutations.stampForPublish(plan, now: 50, replacing: 0).updatedAt == 101)
        #expect(PlannerMutations.stampForPublish(plan, now: 150, replacing: 201).updatedAt == 202)
        #expect(PlannerMutations.stampForPublish(plan, now: 200, replacing: 200).updatedAt == 201)
        #expect(PlannerMutations.stampForPublish(plan, now: 200, replacing: 0).createdAt == 50)
    }

    @Test func stampFillsAMissingCreatedAtAndSurvivesAbsurdStamps() throws {
        #expect(PlannerMutations.stampForPublish(plan(createdAt: 0, updatedAt: 0), now: 7, replacing: 0).createdAt == 7)
        let huge = plan(updatedAt: 1, extra: ["updatedAt": .double(1e300)])
        #expect(PlannerMutations.stampForPublish(huge, now: 7, replacing: .max).updatedAt == .max)
    }

    // MARK: - Relays

    @Test func writeTargetsDropExcludedRelaysInAnySpelling() {
        let relays = ["wss://nos.lol", "wss://pantry.zap.cooking", "WSS://Pantry.Zap.Cooking/", "wss://relay.primal.net", "junk"]
        #expect(PlannerLogic.writeTargets(relays, excluding: ["wss://pantry.zap.cooking/"])
            == ["wss://nos.lol", "wss://relay.primal.net"])
    }
}
