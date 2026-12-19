import Foundation

/// Making a grocery list from a planned week. Port of Android
/// `mealplan/GroceryGeneration.kt` and the rules in `GenerateGrocerySheet.kt`;
/// `grocery-generation.vectors.json` fixes the shared parts. Loading the recipes and
/// saving the list are the caller's job.
nonisolated enum GroceryGeneration {

    struct WeekRecipes: Equatable {
        /// Each planned recipe's address once, in day and meal order.
        let addresses: [String]
        /// Meals written as text, which are skipped and reported.
        let textCount: Int
        /// Planned recipes, counting repeats.
        let recipeSlotCount: Int
    }

    struct Row: Equatable {
        let ingredient: IngredientParser.ParsedIngredient
        let recipeId: String
    }

    /// One planned recipe, with its ingredient lines. `lines` is nil if it didn't load.
    struct Recipe: Equatable {
        let address: String
        let lines: [String]?
    }

    enum Outcome: Equatable {
        case list(GroceryList)
        case noRecipeLoaded
        /// Recipes loaded, but there was nothing in them to add.
        case noIngredients
    }

    /// What a list could be made from, or nil when it mustn't be: the week isn't fully
    /// loaded, or a newer app made it and it may have meals this version can't see.
    static func recipes(in week: PlannerWeekState?) -> WeekRecipes? {
        guard let week, week.canMutate, let plan = week.plan else { return nil }
        return recipes(in: plan)
    }

    static func recipes(in plan: MealPlan) -> WeekRecipes {
        var addresses: [String] = []
        var textCount = 0
        var recipeSlotCount = 0
        for slot in slots(of: plan) {
            switch slot["type"]?.stringValue {
            case "text": textCount += 1
            case "recipe":
                recipeSlotCount += 1
                if let address = slot["a"]?.stringValue, !address.isEmpty { addresses.append(address) }
            default: break
            }
        }
        return WeekRecipes(addresses: WebText.distinct(addresses), textCount: textCount, recipeSlotCount: recipeSlotCount)
    }

    /// What to call a recipe that didn't load: the title saved in the plan, or the
    /// address after its second colon. A recipe's ID can contain colons itself.
    static func name(of address: String, in plan: MealPlan) -> String {
        for slot in slots(of: plan) where slot["type"]?.stringValue == "recipe" {
            if let a = slot["a"]?.stringValue, WebText.same(a, address),
               let title = slot["title"]?.stringValue, !WebText.trim(title).isEmpty { return title }
        }
        let parts = address.split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false)
        return parts.count == 3 && !parts[2].isEmpty ? String(parts[2]) : address
    }

    /// Nil for an invalid week id. Web finds a week's list by this exact title.
    static func title(for weekId: String) -> String? {
        MealPlanWeek.displayRange(weekId).map { "Groceries — \($0)" }
    }

    /// One row per ingredient line, in recipe order.
    static func rows(from recipes: [Recipe]) -> [Row] {
        recipes.flatMap { recipe in
            (recipe.lines ?? []).map { Row(ingredient: IngredientParser.parse($0), recipeId: recipe.address) }
        }
    }

    /// Drops a row whose name (ignoring case) and amount both match an earlier one.
    /// Amounts are never added up.
    static func deduplicated(_ rows: [Row]) -> [Row] {
        var seen = Set<[UInt8]>()
        return rows.filter {
            let key = WebText.lowercase(WebText.trim($0.ingredient.name)) + "|" + WebText.trim($0.ingredient.quantity)
            return seen.insert(WebText.key(key)).inserted
        }
    }

    /// A new list with every link and item in it, so that it takes one save. Never sets
    /// `sourceWeekId`: web uses that for lists it keeps in step with a week.
    static func makeList(title: String, recipes: [Recipe], now: Int = NostrClock.now()) -> Outcome {
        let loaded = recipes.filter { $0.lines != nil }
        guard !loaded.isEmpty else { return .noRecipeLoaded }
        let rows = deduplicated(rows(from: loaded))
        guard !rows.isEmpty else { return .noIngredients }
        return .list(GroceryList(
            title: title,
            recipeLinks: loaded.map(\.address),
            items: rows.map {
                GroceryItem(name: $0.ingredient.name, quantity: $0.ingredient.quantity,
                            category: $0.ingredient.category, recipeId: $0.recipeId, addedAt: now)
            },
            now: now
        ))
    }

    private static func slots(of plan: MealPlan) -> [MealPlanJSON.Object] {
        MealPlanDayKey.allCases.flatMap { day in MealSlotKey.allCases.compactMap { plan.slot(day, $0) } }
    }
}
