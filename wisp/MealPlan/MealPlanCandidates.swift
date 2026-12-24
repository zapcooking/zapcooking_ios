import Foundation

/// A recipe Cheffy may pick, made from the event it was published as. Port of web
/// `recipeDiscoveryService.ts` and Android `mealplan/MealPlanCandidates.kt`.
nonisolated struct MealPlanCandidate: Sendable {
    let recipe: MealPlanGeneration.Recipe
    /// For the preview only. `recipe` is what gets sent.
    let image: String?
    let event: NostrEvent

    var a: String { recipe.a }

    /// Nil when the event can't be a recipe's address, or the recipe is hidden.
    ///
    /// The tags are the event's own. `RecipeParser` drops the `zapcooking-` part, and
    /// with it the difference between a category and any other word.
    init?(_ event: NostrEvent) {
        let dTag = RecipeParser.dTag(event)
        let a = "\(event.kind):\(event.pubkey):\(dTag)"
        guard MealPlanGeneration.isRecipeAddress(a), !HiddenRecipes.isHidden(event) else { return nil }
        func first(_ name: String) -> String? {
            event.tags.first { $0.count >= 2 && $0[0] == name }.map { WebText.trim($0[1]) }.flatMap { $0.isEmpty ? nil : $0 }
        }
        let details = RecipeParser.parseContent(event.content).details
        func detail(_ name: String, _ written: String?) -> String? {
            first(name) ?? written.flatMap { $0.isEmpty ? nil : $0 }
        }
        recipe = MealPlanGeneration.Recipe(
            a: a,
            title: MealPlanGeneration.capped(first("title") ?? dTag, MealPlanGeneration.maxTitle),
            tags: Self.tags(event),
            ingredients: Self.ingredients(event),
            prepTime: detail("prep_time", details.prepTime),
            cookTime: detail("cook_time", details.cookTime),
            servings: detail("servings", details.servings)
        )
        image = first("image")
        self.event = event
    }

    private static func tags(_ event: NostrEvent) -> [String] {
        let values = event.tags.filter { $0.count >= 2 && $0[0] == "t" }.map { WebText.lowercase(WebText.trim($0[1])) }
        // Only exactly these two: `zapcooking-breakfast` has to stay.
        return unique(values.filter { $0 != "zapcooking" && $0 != "nostrcooking" }, MealPlanGeneration.maxTags)
    }

    private static func ingredients(_ event: NostrEvent) -> [String] {
        var lines = event.tags.filter { $0.first == "ingredient" && $0.count >= 2 }
            .map { $0.count >= 4 && !$0[3].isEmpty ? $0[3] : $0[1] }.filter { !$0.isEmpty }
        if lines.isEmpty {
            lines = IngredientParser.ingredients(in: event.content).map { $0.name.isEmpty ? $0.originalText : $0.name }
        }
        return unique(lines.map(withoutAmount), MealPlanGeneration.maxIngredients)
    }

    private static let bullet = try! NSRegularExpression(pattern: "^[-*•]\(WebText.whitespaceClass)+")
    /// Web's simple version, not the grocery list's parser.
    private static let amount: NSRegularExpression = {
        let space = WebText.whitespaceClass
        return try! NSRegularExpression(
            pattern: "^[0-9](?:[0-9/.\\-¼½¾⅓⅔⅛⅜⅝⅞]|\(space))*"
                + "(?:cups?|tbsp|tsp|oz|lbs?|g|kg|ml|l|cloves?|cans?|slices?)?\(space)+",
            options: .caseInsensitive
        )
    }()

    private static func withoutAmount(_ line: String) -> String {
        func removing(_ regex: NSRegularExpression, from text: String) -> String {
            let text = text as NSString
            guard let match = regex.firstMatch(in: text as String, range: NSRange(location: 0, length: text.length))
            else { return text as String }
            return text.substring(from: match.range.length)
        }
        let clean = WebText.trim(removing(bullet, from: line))
        let name = WebText.trim(removing(amount, from: clean))
        return name.isEmpty ? clean : name
    }

    /// The first `limit` different texts, ignoring case.
    private static func unique(_ values: [String], _ limit: Int) -> [String] {
        var seen = Set<[UInt8]>()
        let kept = values.map(WebText.trim).filter { !$0.isEmpty && seen.insert(WebText.key(WebText.lowercase($0))).inserted }
        return kept.prefix(limit).map { MealPlanGeneration.capped($0, 80) }
    }

    /// Each recipe once. One found earlier wins.
    static func merge(_ groups: [[MealPlanCandidate]]) -> [MealPlanCandidate] {
        var seen = Set<[UInt8]>()
        return groups.joined().filter { seen.insert(WebText.key($0.a)).inserted }
    }

    /// Off the main thread: a few hundred recipes take a moment to read.
    @concurrent
    static func make(_ events: [NostrEvent]) async -> [MealPlanCandidate] { events.compactMap { MealPlanCandidate($0) } }
}
