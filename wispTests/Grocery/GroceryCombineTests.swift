import Foundation
import Testing
@testable import wisp

/// C1 to C20 of the iOS grocery spec, with the cases from Android's `GroceryCombineTest`
/// and web's `combine.test.ts` that apply here.
struct GroceryCombineTests {

    private func item(_ name: String, _ quantity: String = "", checked: Bool = false, category: String = "other",
                      recipe: String? = nil, id: String? = nil) -> GroceryItem {
        GroceryItem(id: id ?? name, name: name, quantity: quantity, category: category, checked: checked,
                    recipeId: recipe, addedAt: 1)
    }

    private func list(_ items: GroceryItem..., title: String = "Party", notes: String? = nil,
                      links: [String] = []) -> GroceryList {
        list(items, title: title, notes: notes, links: links)
    }

    private func list(_ items: [GroceryItem], title: String = "Party", notes: String? = nil,
                      links: [String] = []) -> GroceryList {
        GroceryList(id: "a", title: title, recipeLinks: links, items: items, now: 10)
            .setting(["notes": notes.map(MealPlanJSON.string)])
    }

    /// C18, on every case: doing it again changes nothing.
    private func combine(_ base: GroceryList, _ mine: GroceryList, _ newer: GroceryList) -> GroceryCombine.Combined {
        let result = GroceryCombine.combine(base: base, mine: mine, newer: newer)
        #expect(GroceryCombine.combine(base: base, mine: result.list, newer: newer).list == result.list)
        #expect(GroceryCombine.combine(base: newer, mine: result.list, newer: newer).list == result.list)
        #expect(!GroceryCombine.combine(base: base, mine: result.list, newer: result.list).changed)
        return result
    }

    private let recipeA = "30023:p:a", recipeB = "30023:p:b"

    private func edited(_ item: GroceryItem, name: String? = nil, quantity: String? = nil) -> GroceryItem {
        GroceryMutations.edit(item.id, in: list(item), name: name ?? item.name, quantity: quantity ?? item.quantity,
                              category: item.category).items[0]
    }

    private func source(_ quantity: String) -> MealPlanJSON {
        .array([.object(["recipeId": .string(recipeA), "occurrenceId": .string("mon:dinner"), "quantity": .string(quantity)])])
    }

    // MARK: - C1, C2, C3, C14, C15, C20

    @Test func changesFromBothAreKept() {
        let base = list(item("Milk"), item("Eggs", "6"), item("Tea"), item("Salt"))
        let mine = list(edited(item("Milk"), quantity: "2"), item("Eggs", "6"), item("Salt", checked: true), item("Rice"))
        let newer = list(item("Milk"), item("Eggs", "12"), item("Tea"), item("Salt"), item("Bread"))
        let result = combine(base, mine, newer)
        #expect(result.list.items.map(\.name) == ["Milk", "Eggs", "Salt", "Bread", "Rice"])
        #expect(result.list.items.map(\.quantity) == ["2", "12", "", "", ""])
        #expect(result.list.items.map(\.checked) == [false, false, true, false, false])
        #expect(result.changed && result.kept.isEmpty)
    }

    @Test func anAmountHereAndACategoryThereAreBothKept() {
        let was = item("Flour", "3 cups").setting([
            "origin": .string("recipe"), "unit": .string("cup"), "normalizedName": .string("flour"), "sources": source("3 cups"),
        ])
        let there = was.setting(["category": .string("baking"), "future": .int(1)])
        let result = combine(list(was), list(edited(was, quantity: "5 cups")), list(there)).list.items[0]
        #expect(result.quantity == "5 cups" && result.category == "baking")
        #expect(result.json["origin"] == .string("manual") && result.json["future"] == .int(1))
        for key in ["unit", "normalizedName", "sources"] { #expect(result.json[key] == nil) }
    }

    @Test func theSameFieldChangedOnBothIsTheOneHere() {
        let was = item("Milk", "1")
        let result = combine(list(was), list(edited(was, quantity: "2")), list(edited(was, quantity: "3")))
        #expect(result.list.items.map(\.quantity) == ["2"])
    }

    @Test func theSameThingTypedOnBothStaysAsTwoRows() {
        let result = combine(list(), list(item("Milk", id: "1")), list(item("Milk", id: "2")))
        #expect(result.list.items.map(\.id) == ["2", "1"])
    }

    @Test func titleAndNotes() {
        let base = list(title: "Party", notes: "n")
        let both = combine(base, list(title: "Big party", notes: "n"), list(title: "Party", notes: "m")).list
        #expect(both.title == "Big party" && both.notes == "m")
        let here = combine(base, list(title: "Here", notes: "here"), list(title: "There", notes: "there")).list
        #expect(here.title == "Here" && here.notes == "here")
        #expect(combine(base, list(title: "Party"), list(title: "Party", notes: "there")).list.json["notes"] == nil)
    }

    @Test func withNoChangeTheNewerVersionIsTheResult() {
        let base = list(item("Milk"), notes: "n", links: [recipeA])
        let newer = list(item("Eggs"), item("Tea"), title: "New", links: [recipeB]).stampedForPublish(now: 99)
        #expect(combine(base, base, newer) == .init(list: newer, kept: [], changed: false))
        // Nor is there anything to save when the same change is already there.
        let added = list(item("Milk"), item("Eggs"), links: [recipeA])
        #expect(!combine(list(item("Milk")), added, added).changed)
    }

    /// Swift's `==` says these are the same title, which would drop the edit.
    @Test func anAccentWrittenAnotherWayIsAChange() {
        let base = list(title: "caf\u{E9}")
        let result = combine(base, list(title: "cafe\u{301}"), base)
        #expect(result.changed)
        #expect(result.list.title.unicodeScalars.count == 5)
    }

    // MARK: - C4 to C7: removed on one, changed on the other

    private func realChanges(to was: GroceryItem) -> [GroceryItem] {
        [edited(was, name: "Oat milk"), edited(was, quantity: "2"),
         was.setting(["recipeId": .string(recipeB)]), was.setting(["recipeId": nil]),
         was.setting(["sources": source("9")]), was.setting(["sources": nil])]
    }

    private func smallChanges(to was: GroceryItem) -> [GroceryItem] {
        [was.setting(["checked": .bool(true)]), was.setting(["category": .string("dairy")]),
         was.setting(["addedAt": .int(5)]), was.setting(["quantity": .string(" 1 ")]),
         was.setting(["unit": .string("l")])]
    }

    @Test func removedThereAndChangedHereStays() {
        let was = item("Milk", "1", recipe: recipeA).setting(["sources": source("1")])
        for now in realChanges(to: was) { #expect(combine(list(was), list(now), list()).list.items == [now]) }
        for now in smallChanges(to: was) {
            #expect(combine(list(was), list(now), list()) == .init(list: list(), kept: [], changed: false))
        }
    }

    @Test func removedHereAndChangedThereStaysAndIsNamed() {
        let was = item("Milk", "1", recipe: recipeA).setting(["sources": source("1")])
        for there in realChanges(to: was) {
            #expect(combine(list(was), list(), list(there)) == .init(list: list(there), kept: ["Milk"], changed: false))
        }
        for there in smallChanges(to: was) {
            let result = combine(list(was), list(), list(there))
            #expect(result.list.items.isEmpty && result.kept.isEmpty && result.changed)
        }
        let moved = combine(list(was, item("Tea")), list(item("Tea")), list(item("Tea"), was))
        #expect(moved.list.items.map(\.name) == ["Tea"] && moved.kept.isEmpty)
    }

    // MARK: - C8 to C12: ticks

    private func tick(_ was: GroceryItem, _ mine: GroceryItem, _ newer: GroceryItem) -> String {
        let item = combine(list(was), list(mine), list(newer)).list.items[0]
        return item.quantity + (item.checked ? " ticked" : "")
    }

    @Test func aTickCountsForTheAmountItWasMadeOn() {
        let one = item("Milk", "1"), oneTicked = item("Milk", "1", checked: true)
        let three = item("Milk", "3"), threeTicked = item("Milk", "3", checked: true)
        #expect(tick(one, oneTicked, one) == "1 ticked")
        #expect(tick(one, one, oneTicked) == "1 ticked")
        #expect(tick(one, oneTicked, three) == "3") // C8
        #expect(tick(one, oneTicked, threeTicked) == "3 ticked") // C9
        #expect(tick(one, three, oneTicked) == "3") // C10
        #expect(tick(one, threeTicked, one) == "3 ticked") // C11
        #expect(tick(one, one, threeTicked) == "3 ticked")
        #expect(tick(oneTicked, oneTicked, threeTicked) == "3 ticked")
        #expect(tick(oneTicked, threeTicked, oneTicked) == "3 ticked")
        #expect(tick(oneTicked, one, oneTicked) == "1")
        #expect(tick(oneTicked, oneTicked, one) == "1")
    }

    /// C12: a rename drops web's `unit`, but the cook still sees "3 cups".
    @Test func renamingAnItemKeepsATickFromTheOtherDevice() {
        let was = item("Flour", "3 cups").setting(["unit": .string("cup")])
        let renamed = edited(was, name: "Rye flour"), ticked = was.setting(["checked": .bool(true)])
        #expect(renamed.json["unit"] == nil)
        for (mine, newer) in [(renamed, ticked), (ticked, renamed)] {
            let result = combine(list(was), list(mine), list(newer)).list.items[0]
            #expect(result.name == "Rye flour" && result.quantity == "3 cups" && result.checked)
        }
    }

    // MARK: - C13, C16, C17

    @Test func clearCheckedKeepsOnlyWhatChangedThere() {
        let items = ["A", "B", "C"].map { item($0, "1", checked: true) }
        let base = list(items + [item("D")])
        let mine = GroceryMutations.remove(base.items.filter(\.checked).map(\.id), from: base)
        let newer = list(items[0].setting(["checked": .bool(false)]), items[1].setting(["quantity": .string("2")]), items[2], item("D"))
        let result = combine(base, mine, newer)
        #expect(result.list.items.map(\.name) == ["B", "D"])
        #expect(result.kept == ["B"])
    }

    @Test func linksFromBothAreKeptAndAUsedOneIsNotRemoved() {
        let x = "30023:p:x", y = "30023:p:y", z = "30023:p:z"
        #expect(combine(list(links: [x]), list(links: [x, y]), list(links: [x, z])).list.recipeLinks == [x, z, y])
        #expect(combine(list(links: [x, y]), list(links: [y]), list(links: [x, y, z])).list.recipeLinks == [y, z])

        let milk = item("Milk", "1", recipe: x), tea = item("Tea", recipe: x)
        let result = combine(list(milk, tea, links: [x]), list(), list(edited(milk, quantity: "2"), tea, links: [x]))
        #expect(result.list.items.map(\.name) == ["Milk"] && result.list.recipeLinks == [x])
        let shared = item("Milk", "2").setting(["sources": source("2")])
        #expect(combine(list(item("Milk", "1"), links: [recipeA]), list(), list(shared, links: [recipeA])).list.recipeLinks == [recipeA])
    }

    @Test func whatIOSDoesNotCompareComesFromTheNewerVersion() throws {
        func version(_ value: Int, _ odd: String) throws -> GroceryList {
            try #require(GroceryList.parse(
                #"{"future":{"v":\#(value)},"items":[{"id":"1","name":"a","x":\#(value)},\#(odd)],"pantryCovered":[{"name":"\#(value)"}],"stats":{"n":\#(value)},"title":"T","updatedAt":1}"#,
                id: "a", tags: [], eventDate: 1
            ))
        }
        let base = try version(1, #"{"id":"2","name":5}"#), newer = try version(2, #"{"id":"2","name":6}"#)
        let mine = GroceryMutations.add([item("Rice")], to: GroceryMutations.setChecked("1", in: base, to: true))
        let result = combine(base, mine, newer).list
        for key in ["future", "pantryCovered", "stats", "title"] { #expect(result.json[key] == newer.json[key]) }
        #expect(result.rawItems[1] == newer.rawItems[1])
        #expect(result.rawItems[0] == .object(GroceryMutations.setChecked("1", in: newer, to: true).items[0].json))
        #expect(result.rawItems.count == 3)
    }

    /// Readable here, not there: it stays as it is there, and isn't added a second time.
    @Test func anItemThatBecameUnreadableStaysOnce() {
        let was = item("Milk", "1")
        let newer = list().setting(["items": .array([.object(["id": .string("Milk"), "name": .int(5)])])])
        #expect(!combine(list(was), list(edited(was, quantity: "2")), newer).changed)
        #expect(!combine(list(was), list(), newer).changed)
    }

    @Test func repeatedIdsDoNotCrashOrLoseARow() {
        let twice = list(item("A", id: "1"), item("B", id: "1"))
        #expect(combine(twice, twice, twice) == .init(list: twice, kept: [], changed: false))
    }

    // MARK: - C19 and C21 to C27: our own earlier saves

    /// Saves sent one after the other while `confirmed` stayed the same. Only the last ten are kept.
    private func saves(_ confirmed: GroceryList, _ lists: GroceryList...) -> [SentGroceryList] { saves(confirmed, lists) }

    private func saves(_ confirmed: GroceryList, _ lists: [GroceryList]) -> [SentGroceryList] {
        lists.enumerated().reduce(into: []) { sent, next in
            sent.append(SentGroceryList(
                version: .init(date: 100 + next.offset, id: "save \(next.offset)"), list: next.element,
                confirmed: confirmed, earlier: sent
            ))
            sent = sent.suffix(SentGroceryList.kept)
        }
    }

    private func onto(_ newer: GroceryList, _ mine: GroceryList, confirmed: GroceryList, sent: [SentGroceryList],
                      eventId: String = "other") -> GroceryList {
        combine(GroceryCombine.base(for: newer, eventId: eventId, confirmed: confirmed, sent: sent), mine, newer).list
    }

    private func names(_ list: GroceryList) -> [String] { list.items.map(\.name) }

    @Test("C21: built on the first save, so what the second one added is still ours")
    func builtOnTheFirstSave() {
        let milk = item("Milk"), eggs = item("Eggs"), tea = item("Tea"), confirmed = list(milk)
        let mine = list(milk, eggs, tea)
        let result = onto(list(milk, eggs, item("Bread")), mine, confirmed: confirmed, sent: saves(confirmed, list(milk, eggs), mine))
        #expect(names(result) == ["Milk", "Eggs", "Bread", "Tea"])
    }

    @Test("C22: built on the second save, so what it removed is gone")
    func builtOnTheSecondSave() {
        let milk = item("Milk"), eggs = item("Eggs"), rice = item("Rice"), confirmed = list(milk)
        let mine = list(milk, eggs, item("Tea"), rice)
        let result = onto(list(milk, eggs, rice), mine, confirmed: confirmed, sent: saves(confirmed, list(milk, eggs), mine))
        #expect(names(result) == ["Milk", "Eggs", "Rice"])
    }

    @Test("C23: a load found our second save, then Tea was removed somewhere else")
    func removedAfterALoadFoundOurSave() {
        let milk = item("Milk"), eggs = item("Eggs"), confirmed = list(milk), mine = list(milk, eggs, item("Tea"))
        let sent = saves(confirmed, list(milk, eggs), mine)
        #expect(names(onto(mine, mine, confirmed: confirmed, sent: sent, eventId: "save 1")) == names(mine))
        #expect(names(onto(list(milk, eggs), mine, confirmed: mine, sent: sent)) == ["Milk", "Eggs"])
    }

    @Test("C24: a tick in a save that didn't arrive isn't lost")
    func aTickInTheSecondSave() {
        let milk = item("Milk"), eggs = item("Eggs"), confirmed = list(milk)
        let mine = list(item("Milk", checked: true), eggs)
        let result = onto(list(milk, eggs, item("Bread")), mine, confirmed: confirmed, sent: saves(confirmed, list(milk, eggs), mine))
        #expect(names(result) == ["Milk", "Eggs", "Bread"])
        #expect(result.items.map(\.checked) == [true, false, false])
    }

    @Test("C25: the save it was built on is no longer remembered")
    func builtOnAForgottenSave() {
        let milk = item("Milk"), eggs = item("Eggs"), tea = item("Tea"), confirmed = list(milk)
        let mine = list(milk, eggs, tea)
        let sent = saves(confirmed, [list(milk, eggs)] + Array(repeating: mine, count: 10))
        #expect(sent.count == 10)
        let result = onto(list(milk, eggs, item("Bread")), mine, confirmed: confirmed, sent: sent)
        #expect(names(result) == ["Milk", "Eggs", "Bread", "Tea"])
    }

    @Test("C26 and C27: a save that went through isn't the base for a later version")
    func anOldSaveIsNotTheBase() {
        let milk = item("Milk"), ticked = item("Milk", checked: true), eggs = item("Eggs"), bread = item("Bread")
        let sent = saves(list(milk), list(milk, eggs)), confirmed = list(milk, eggs, bread)
        let c26 = onto(list(ticked, eggs, bread), list(milk, eggs), confirmed: confirmed, sent: sent)
        let c27 = onto(list(milk, eggs), list(ticked, eggs, bread), confirmed: confirmed, sent: sent)
        for result in [c26, c27] {
            #expect(names(result) == ["Milk", "Eggs"])
            #expect(result.items.first?.checked == true)
        }
    }

    @Test func theBaseIsOurOwnSaveOrTheOneThatFirstAddedAnItem() {
        let confirmed = list(item("Milk"))
        let sent = saves(confirmed, list(item("Milk"), item("Eggs")), list(item("Milk"), item("Eggs"), item("Tea")))
        func base(_ id: String, _ items: GroceryItem...) -> GroceryList {
            GroceryCombine.base(for: list(items), eventId: id, confirmed: confirmed, sent: sent)
        }
        #expect(base("save 0") == sent[0].list)
        #expect(base("other", item("Tea")) == sent[1].list)
        #expect(base("other", item("Eggs")) == sent[0].list)
        #expect(base("other", item("Milk")) == confirmed)
    }

    @Test func anItemAddedInASaveThatLookedFailedCanBeRemoved() {
        let confirmed = list(item("Milk")), sent = list(item("Milk"), item("Eggs")), mine = list(item("Milk"))
        let newer = list(item("Milk"), item("Eggs"), item("Tea"))
        for (id, newer) in [("save 0", sent), ("other", newer)] {
            let base = GroceryCombine.base(for: newer, eventId: id, confirmed: confirmed,
                                           sent: saves(confirmed, sent))
            let result = combine(base, mine, newer)
            #expect(!result.list.items.contains { $0.name == "Eggs" })
            #expect(result.kept.isEmpty)
        }
    }

    @Test func withNothingKnownEverythingHereCountsAsTheCooks() {
        let newer = list(item("Oil"), title: "Other", links: [recipeA]), mine = list(item("Milk"), links: [recipeB])
        let base = GroceryCombine.base(for: newer, eventId: "x", confirmed: nil, sent: [])
        let result = combine(base, mine, newer).list
        #expect(result.title == "Party")
        #expect(result.items.map(\.name) == ["Oil", "Milk"])
        #expect(result.recipeLinks == [recipeA, recipeB])
    }

    // MARK: - C18 on many lists

    /// As in `combine` above, for every mix of small item states.
    @Test func combiningAgainNeverChangesTheResult() {
        let states: [GroceryItem?] = [nil] + ["1", "2"].flatMap { quantity in
            [false, true].flatMap { checked in
                [nil, "l"].map { unit in
                    item("Milk", quantity, checked: checked).setting(["unit": unit.map(MealPlanJSON.string)])
                }
            }
        }
        for was in states {
            for mine in states {
                for newer in states {
                    let lists = [was, mine, newer].map { list([$0].compactMap { $0 }) }
                    let result = GroceryCombine.combine(base: lists[0], mine: lists[1], newer: lists[2]).list
                    #expect(GroceryCombine.combine(base: lists[0], mine: result, newer: lists[2]).list == result)
                    #expect(!GroceryCombine.combine(base: lists[0], mine: result, newer: result).changed)
                    // Both changed the amount to the same text: `unit` may go back to the newer
                    // version's, since nothing compares it. What the cook sees stays the same.
                    let again = GroceryCombine.combine(base: lists[2], mine: result, newer: lists[2]).list
                    #expect(again.items.map { $0.setting(["unit": nil]) } == result.items.map { $0.setting(["unit": nil]) })
                }
            }
        }
    }
}
