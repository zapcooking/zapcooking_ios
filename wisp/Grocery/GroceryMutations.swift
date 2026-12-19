import Foundation

/// The cook's edits. Each returns a new list and leaves everything it doesn't own as it
/// was. The date isn't touched; `stampedForPublish` sets it once per save. Port of
/// Android `repo/GroceryMutations.kt`.
nonisolated enum GroceryMutations {

    /// A blank title leaves the old one.
    static func rename(_ list: GroceryList, to title: String) -> GroceryList {
        WebText.trim(title).isEmpty ? list : list.setting(["title": .string(title)])
    }

    /// Blank notes clear them.
    static func setNotes(_ list: GroceryList, to notes: String) -> GroceryList {
        list.setting(["notes": WebText.trim(notes).isEmpty ? nil : .string(notes)])
    }

    static func add(_ items: [GroceryItem], to list: GroceryList) -> GroceryList {
        list.setting(["items": .array(list.rawItems + items.map { .object($0.json) })])
    }

    /// A changed name or amount makes the item the cook's own (contract rule 5): web
    /// would otherwise replace it when it adds up the recipes again. A blank name leaves
    /// the old one.
    static func edit(_ itemId: String, in list: GroceryList, name: String, quantity: String,
                     category: String) -> GroceryList {
        update(itemId, in: list) { item in
            var changes: [String: MealPlanJSON?] = [:]
            if !WebText.same(item.category, category) { changes["category"] = .string(category) }
            let renamed = !WebText.trim(name).isEmpty && !GroceryCombine.sameText(item.name, name)
            let requantified = !GroceryCombine.sameText(item.quantity, quantity)
            if renamed { changes["name"] = .string(name) }
            if requantified { changes["quantity"] = .string(quantity) }
            if renamed || requantified {
                changes["origin"] = .string("manual")
                for key in ["sources", "unit", "normalizedName"] { changes[key] = .some(nil) }
            }
            return item.setting(changes)
        }
    }

    static func setChecked(_ itemId: String, in list: GroceryList, to checked: Bool) -> GroceryList {
        update(itemId, in: list) { $0.setting(["checked": .bool(checked)]) }
    }

    /// Also Clear checked: pass the items that were checked on screen. An item that can't
    /// be read is never removed.
    static func remove(_ itemIds: [String], from list: GroceryList) -> GroceryList {
        let removed = Set(itemIds.map(WebText.key))
        return list.setting(["items": .array(list.rawItems.filter { raw in
            GroceryItem(json: raw).map { !removed.contains(WebText.key($0.id)) } ?? true
        })])
    }

    /// Adds a link once.
    static func addRecipeLink(_ address: String, to list: GroceryList) -> GroceryList {
        list.setting(["recipeLinks": .array(WebText.distinct(list.recipeLinks + [address]).map(MealPlanJSON.string))])
    }

    private static func update(_ itemId: String, in list: GroceryList,
                               _ change: (GroceryItem) -> GroceryItem) -> GroceryList {
        list.setting(["items": .array(list.rawItems.map { raw in
            guard let item = GroceryItem(json: raw), WebText.same(item.id, itemId) else { return raw }
            return .object(change(item).json)
        })])
    }
}
