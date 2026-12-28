import Foundation

/// One version of a list: its date and event id.
nonisolated struct GroceryVersion: Equatable {
    let date: Int
    let id: String

    /// Nothing on relays yet.
    static let none = GroceryVersion(date: 0, id: "")

    init(date: Int, id: String) {
        self.date = date
        self.id = id
    }

    init(_ event: NostrEvent) { self.init(date: event.createdAt, id: event.id) }

    /// Decided as relays do: by date, then the lowest id.
    func isNewer(than other: GroceryVersion) -> Bool {
        !id.isEmpty && PlannerLogic.supersedes(createdAt: date, id: id, overCreatedAt: other.date, id: other.id)
    }
}

/// A save that was signed and sent, whether or not any relay is known to have it.
nonisolated struct SentGroceryList: Equatable {
    /// How many are remembered for each list.
    static let kept = 10

    let version: GroceryVersion
    let list: GroceryList
    /// Ids of the items that were in no version before this one.
    let added: [String]

    /// `confirmed` and `earlier` are what came before. Worked out when it's sent: once
    /// older saves are forgotten, their items would look as if they were added here.
    init(version: GroceryVersion, list: GroceryList, confirmed: GroceryList?, earlier: [SentGroceryList]) {
        self.version = version
        self.list = list
        let before = Set((earlier.map(\.list) + [confirmed].compactMap { $0 }).flatMap(\.items).map { WebText.key($0.id) })
        added = list.items.map(\.id).filter { !before.contains(WebText.key($0)) }
    }
}

/// Puts the cook's changes on top of a newer version of a list, saved somewhere else.
/// Port of Android `repo/GroceryCombine.kt`, plus `sources` from web
/// `grocery/combine.ts`. All three apps must give the same result.
///
/// The cook's changes are the difference between `base`, the version they started from,
/// and `mine`. The result is built from the newer version's own JSON, so whatever isn't
/// compared here stays exactly as it is there.
nonisolated enum GroceryCombine {

    struct Combined: Equatable {
        let list: GroceryList
        /// Ids of items removed here, but kept because they were changed somewhere else.
        let kept: [String]
        /// The result differs from the newer version, so it has to be saved.
        let changed: Bool
    }

    static func sameText(_ a: String?, _ b: String?) -> Bool {
        WebText.same(WebText.trim(a ?? ""), WebText.trim(b ?? ""))
    }

    static func combine(base: GroceryList, mine: GroceryList, newer: GroceryList) -> Combined {
        let before = itemsById(base), here = itemsById(mine)
        // Ids of unreadable items too, so that one isn't added a second time below.
        let there = Set(newer.rawItems.compactMap { $0.objectValue?["id"]?.stringValue }.map(WebText.key))
        var items: [MealPlanJSON] = []
        var kept: [String] = []

        for raw in newer.rawItems {
            guard let theirs = GroceryItem(json: raw) else {
                items.append(raw)
                continue
            }
            let key = WebText.key(theirs.id)
            switch (before[key], here[key]) {
            case (let was?, let now?): items.append(.object(applyEdit(was: was, mine: now, theirs: theirs).json))
            // Added there, or nothing to compare with, so nothing says the cook changed it.
            case (nil, _): items.append(raw)
            case (let was?, nil):
                if isChanged(was, theirs) {
                    items.append(raw)
                    kept.append(theirs.id)
                }
            }
        }
        for now in mine.items where !there.contains(WebText.key(now.id)) {
            // Added here, or removed there and changed here.
            if before[WebText.key(now.id)].map({ isChanged($0, now) }) ?? true { items.append(.object(now.json)) }
        }

        let baseLinks = keys(base.recipeLinks), myLinks = keys(mine.recipeLinks)
        let used = keys(items.compactMap(GroceryItem.init(json:)).flatMap { item in
            [item.recipeId].compactMap { $0 } + item.sources.map(\.recipeId)
        })
        let links = newer.recipeLinks.filter {
            let key = WebText.key($0)
            return !baseLinks.contains(key) || myLinks.contains(key) || used.contains(key)
        } + mine.recipeLinks.filter { !baseLinks.contains(WebText.key($0)) }

        var changes: [String: MealPlanJSON?] = [
            "items": .array(items),
            "recipeLinks": .array(WebText.distinct(links).map(MealPlanJSON.string)),
        ]
        if !WebText.same(base.title, mine.title) { changes["title"] = .some(mine.json["title"]) }
        if !sameText(base.notes, mine.notes), !sameText(mine.notes, newer.notes) {
            changes["notes"] = .some(mine.json["notes"])
        }
        let list = newer.setting(changes)
        if sameJSON(list.json, newer.json) { return Combined(list: newer, kept: kept, changed: false) }
        return Combined(
            list: list.setting(["updatedAt": .int(Int64(max(mine.updatedAt, newer.updatedAt)))]),
            kept: kept, changed: true
        )
    }

    /// What the newer version was built on. A save can reach a relay even though it looked
    /// like it failed. If the newer version is one of those, or holds an item first added in
    /// one, the cook's changes are the ones made since. An item in the confirmed version says
    /// nothing: the newer version can have it from there. `sent` is oldest first.
    static func base(for newer: GroceryList, eventId: String, confirmed: GroceryList?,
                     sent: [SentGroceryList]) -> GroceryList {
        let ids = keys(newer.items.map(\.id)), known = keys(confirmed?.items.map(\.id) ?? [])
        for save in sent.reversed() {
            if save.version.id == eventId { return save.list }
            if !keys(save.added).subtracting(known).isDisjoint(with: ids) { return save.list }
        }
        // Nothing known: everything here counts as the cook's, except what can only be one or the other.
        return confirmed ?? newer.setting(["items": .array([]), "recipeLinks": .array([]), "notes": nil])
    }

    // MARK: - Items

    /// What to buy, as the cook sees it. A tick only means anything for the amount it was
    /// made on. Web's `unit` isn't compared: the text already has it ("3 cups"), and a
    /// rename drops the field, which would clear a tick for no reason.
    private static func sameAmount(_ a: GroceryItem, _ b: GroceryItem) -> Bool {
        sameText(a.quantity, b.quantity)
    }

    /// Its name, amount or recipes changed. A tick, a category or a date isn't a change.
    private static func isChanged(_ was: GroceryItem, _ item: GroceryItem) -> Bool {
        !sameText(was.name, item.name) || !sameAmount(was, item)
            || !WebText.same(was.recipeId, item.recipeId) || shares(was) != shares(item)
    }

    /// Each recipe's share of the amount, by the meal it's for.
    private static func shares(_ item: GroceryItem) -> [[UInt8]: [UInt8]] {
        Dictionary(item.sources.map {
            (WebText.key($0.occurrenceId + "|" + $0.recipeId), WebText.key(WebText.trim($0.quantity)))
        }, uniquingKeysWith: { $1 })
    }

    /// The newer item, with only what the cook changed.
    private static func applyEdit(was: GroceryItem, mine: GroceryItem, theirs: GroceryItem) -> GroceryItem {
        var changed: [String] = []
        let sameName = sameText(was.name, mine.name)
        if !sameName { changed.append("name") }
        if !sameText(was.quantity, mine.quantity) { changed.append("quantity") }
        // An edited name or amount is the cook's own (contract rule 5).
        if !sameName || !sameAmount(was, mine) { changed += ["origin", "sources", "unit", "normalizedName"] }
        if !WebText.same(was.category, mine.category) { changed.append("category") }
        if !WebText.same(was.recipeId, mine.recipeId) { changed.append("recipeId") }
        let item = theirs.setting(Dictionary(uniqueKeysWithValues: changed.map { ($0, mine.json[$0]) }))

        let (tick, other) = was.checked != mine.checked ? (mine, theirs) : (theirs, mine)
        let checked = tick.checked && (sameAmount(item, tick) || (other.checked && sameAmount(item, other)))
        return checked == item.checked ? item : item.setting(["checked": .bool(checked)])
    }

    private static func itemsById(_ list: GroceryList) -> [[UInt8]: GroceryItem] {
        Dictionary(list.items.map { (WebText.key($0.id), $0) }, uniquingKeysWith: { $1 })
    }

    private static func keys(_ texts: [String]) -> Set<[UInt8]> { Set(texts.map(WebText.key)) }

    /// By the bytes that would be saved, because Swift's `==` treats `é` written two ways
    /// as equal and would drop that edit.
    static func sameJSON(_ a: MealPlanJSON.Object, _ b: MealPlanJSON.Object) -> Bool {
        guard let a = try? MealPlanJSON.object(a).serialized(), let b = try? MealPlanJSON.object(b).serialized() else {
            return false
        }
        return WebText.same(a, b)
    }
}
