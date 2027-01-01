import Foundation

/// The parts of Plan with Cheffy that don't need a network: choosing which recipes to
/// send, and checking the plan that comes back. Port of web `generation.ts` and
/// Android `mealplan/MealPlanGeneration.kt`.
///
/// Preferences are only for the request. They're never saved in the plan.
nonisolated enum MealPlanGeneration {

    static let maxRecipes = 48
    static let maxNotes = 500
    static let maxAvoided = 20
    static let maxIngredients = 12
    static let maxTags = 8
    static let maxTitle = 120
    static let maxReason = 160

    enum Strategy: String, Sendable {
        case fillEmpty = "fill-empty"
        case replaceSelected = "replace-selected"
    }

    enum Source: String, CaseIterable, Sendable {
        case all
        case myRecipes = "my-recipes"
        case saved
        case explore
    }

    enum Style: String, CaseIterable, Sendable {
        case easy, mediterranean, keto
        case highProtein = "high-protein"
        case vegetarian
        case familyFriendly = "family-friendly"
        case budget, surprise

        var label: String {
            switch self {
            case .easy: "Easy"
            case .mediterranean: "Mediterranean"
            case .keto: "Keto"
            case .highProtein: "High Protein"
            case .vegetarian: "Vegetarian"
            case .familyFriendly: "Family Friendly"
            case .budget: "Budget"
            case .surprise: "Surprise Me"
            }
        }

        var words: [String] {
            switch self {
            case .easy: ["easy", "quick", "simple", "weeknight"]
            case .mediterranean: ["mediterranean", "greek", "italian", "levantine"]
            case .keto: ["keto", "low-carb", "lowcarb", "low carb"]
            case .highProtein: ["high-protein", "highprotein", "protein", "high protein"]
            case .vegetarian: ["vegetarian", "vegan", "plant-based"]
            case .familyFriendly: ["family", "kid", "kids", "family-friendly", "kid-friendly"]
            case .budget: ["budget", "cheap", "affordable", "inexpensive"]
            case .surprise: []
            }
        }
    }

    /// A recipe as it's sent. Every field here reaches the server.
    struct Recipe: Encodable, Equatable, Sendable {
        var a: String
        var title: String
        var tags: [String] = []
        var ingredients: [String] = []
        var prepTime: String?
        var cookTime: String?
        var servings: String?
    }

    struct Preferences: Encodable, Equatable, Sendable {
        var styles: [String] = []
        var maxMinutes: Int?
        var servings: Int?
        var excludeIngredients: [String]?
        var notes: String?
    }

    struct Slot: Encodable, Hashable, Sendable {
        var day: String
        var slot: String

        init(_ day: String, _ slot: String) {
            self.day = day
            self.slot = slot
        }

        init(_ day: MealPlanDayKey, _ slot: MealSlotKey) { self.init(day.rawValue, slot.rawValue) }

        var isKnown: Bool { MealPlanDayKey(rawValue: day) != nil && MealSlotKey(rawValue: slot) != nil }
    }

    /// The body of `POST /api/zappy/meal-plan`. Nil fields are left out. It says which
    /// meals are taken, never what they are.
    struct Request: Encodable, Equatable, Sendable {
        var weekId: String
        var days: [String]
        var mealSlots: [String]
        var strategy: String
        var candidates: [Recipe]
        var preferences = Preferences()
        var occupiedSlots: [Slot]?
        /// The meals to fill, when they aren't simply every day and meal above.
        var fillSlots: [Slot]?
        var excludeCoordinates: [String]?

        /// The meals Cheffy may fill, in order, each once.
        var targets: [Slot] {
            let taken = strategy == Strategy.fillEmpty.rawValue ? Set(occupiedSlots ?? []) : []
            let wanted = fillSlots ?? days.flatMap { day in mealSlots.map { Slot(day, $0) } }
            var seen = Set<Slot>()
            return wanted.filter { $0.isKnown && !taken.contains($0) && seen.insert($0).inserted }
        }
    }

    /// A meal as the server sent it, not checked yet.
    struct Suggestion: Equatable, Sendable {
        var day: String
        var slot: String
        var a: String
        var reason: String?
    }

    /// A meal in the preview.
    struct Meal: Identifiable, Equatable, Sendable {
        let day: MealPlanDayKey
        let slot: MealSlotKey
        let a: String
        let title: String
        var reason: String?
        /// For the preview only. Never sent or saved.
        var image: String?

        var id: String { "\(day.rawValue)-\(slot.rawValue)" }
    }

    enum Rejection: Error, Equatable {
        case empty, unknownDay, unknownSlot, duplicateSlot, occupied, unknownRecipe, unsuitable
    }

    // MARK: - Addresses

    /// The key ends at the second colon. The d-tag is everything after it, and can
    /// contain colons itself.
    static func isRecipeAddress(_ a: String) -> Bool {
        let parts = a.utf8.split(separator: UInt8(ascii: ":"), maxSplits: 2, omittingEmptySubsequences: false)
        return parts.count == 3 && Array(parts[0]) == Array("30023".utf8) && !parts[1].isEmpty && !parts[2].isEmpty
    }

    /// The chosen meals that already have something.
    static func occupied(in plan: MealPlan, days: [MealPlanDayKey], meals: [MealSlotKey]) -> [Slot] {
        days.flatMap { day in meals.filter { plan.slot(day, $0) != nil }.map { Slot(day, $0) } }
    }

    // MARK: - Times

    /// Minutes in text like "1 hr 15 min". Nil when it can't be read.
    static func minutes(_ text: String?) -> Int? {
        guard let text else { return nil }
        let lower = WebText.lowercase(WebText.trim(text))
        func number(_ pattern: String) -> Double? {
            guard let regex = try? NSRegularExpression(pattern: pattern),
                  let match = regex.firstMatch(in: lower, range: NSRange(location: 0, length: (lower as NSString).length))
            else { return nil }
            return Double((lower as NSString).substring(with: match.range(at: 1)))
        }
        let unit = WebText.whitespaceClass + "*(?:%)(?![A-Za-z0-9_])"
        let amount = "([0-9]+(?:\\.[0-9]+)?)"
        let hours = number(amount + unit.replacingOccurrences(of: "%", with: "hours?|hrs?|h")) ?? 0
        let minutes = number(amount + unit.replacingOccurrences(of: "%", with: "minutes?|mins?|m")) ?? 0
        let total = hours * 60 + minutes
        guard let found = total > 0 ? total : number("([0-9]+)"), found > 0 else { return nil }
        // A recipe can say anything, and a huge number would crash `Int`.
        return Int(min(found, 1_000_000_000).rounded())
    }

    static func totalMinutes(_ recipe: Recipe) -> Int? {
        let known = [minutes(recipe.prepTime), minutes(recipe.cookTime)].compactMap { $0 }
        return known.isEmpty ? nil : known.reduce(0, +)
    }

    // MARK: - Choosing recipes

    struct Filter {
        var maxMinutes: Int?
        var avoid: [String] = []
        var styles: [Style] = []
        var meals: [String] = []
        var exclude: Set<String> = []
        var limit = maxRecipes
    }

    /// Drops recipes that clearly don't fit, keeps unknowns, and puts the best first.
    static func choose(
        _ recipes: [Recipe], _ filter: Filter, using random: inout some RandomNumberGenerator
    ) -> [Recipe] {
        let avoid = filter.avoid.map { WebText.lowercase(WebText.trim($0)) }.filter { !$0.isEmpty }
        let isVegetarian = filter.styles.contains(.vegetarian)
        let styleWords = filter.styles.flatMap(\.words)

        var kept = recipes.filter { recipe in
            guard isRecipeAddress(recipe.a), !filter.exclude.contains(recipe.a) else { return false }
            if let limit = filter.maxMinutes, limit > 0, let total = totalMinutes(recipe), total > limit { return false }
            let text = blob(recipe.title, recipe.ingredients)
            if avoid.contains(where: { WebText.contains(text, $0) }) { return false }
            if isVegetarian, !recipe.ingredients.isEmpty, meat.contains(where: { WebText.contains(text, $0) }) { return false }
            return SlotEligibility.fitsAny(title: recipe.title, tags: recipe.tags, meals: filter.meals)
        }

        if filter.styles == [.surprise] {
            kept.shuffle(using: &random)
            return Array(kept.prefix(max(0, filter.limit)))
        }

        func matches(_ recipe: Recipe, _ words: [String]) -> Bool {
            let text = blob(recipe.title, recipe.tags)
            return words.contains { WebText.contains(text, $0) }
        }
        if !styleWords.isEmpty {
            let matching = kept.filter { matches($0, styleWords) }
            // Enough for a week, or the others stay as a fallback.
            kept = matching.count >= 8 ? matching : matching + kept.filter { !matches($0, styleWords) }
        }
        if !styleWords.isEmpty || !filter.meals.isEmpty {
            func score(_ recipe: Recipe) -> Int {
                (matches(recipe, styleWords) ? 3 : 0)
                    + (matches(recipe, filter.meals) ? 2 : 0)
                    + (recipe.prepTime?.isEmpty == false || recipe.cookTime?.isEmpty == false ? 1 : 0)
                    + (recipe.ingredients.isEmpty ? 0 : 1)
            }
            // Swift doesn't promise to keep the order of ties, so compare it too.
            kept = kept.enumerated().map { (index: $0.offset, score: score($0.element), recipe: $0.element) }
                .sorted { ($1.score, $0.index) < ($0.score, $1.index) }
                .map(\.recipe)
        }
        return Array(kept.prefix(max(0, filter.limit)))
    }

    private static func blob(_ title: String, _ words: [String]) -> String {
        WebText.lowercase(([title] + words).filter { !$0.isEmpty }.joined(separator: " "))
    }

    /// Matched anywhere in a word, so "graham cracker" counts as "ham". Same on web
    /// and Android.
    private static let meat = [
        "chicken", "beef", "pork", "lamb", "turkey", "bacon", "sausage", "ham", "steak", "shrimp", "salmon", "tuna",
        "anchovy", "anchovies", "fish", "seafood", "shellfish", "crab", "lobster", "clam", "mussel", "oyster", "duck",
        "venison", "pepperoni", "salami", "prosciutto", "pancetta", "chorizo", "meatball", "ground meat", "ground beef",
    ]

    // MARK: - Checking the plan

    /// One bad meal rejects the whole plan: nothing may reach the planner that wasn't
    /// asked for or wasn't sent. The title comes from our own copy of the recipe.
    static func check(_ suggestions: [Suggestion], against request: Request) throws(Rejection) -> [Meal] {
        guard !suggestions.isEmpty else { throw .empty }
        let targets = Set(request.targets)
        let taken = Set(request.occupiedSlots ?? [])
        var seen = Set<Slot>()
        var meals: [Meal] = []
        for suggestion in suggestions {
            guard let day = MealPlanDayKey(rawValue: suggestion.day) else { throw .unknownDay }
            guard let meal = MealSlotKey(rawValue: suggestion.slot) else { throw .unknownSlot }
            let slot = Slot(day, meal)
            if request.strategy == Strategy.fillEmpty.rawValue, taken.contains(slot) { throw .occupied }
            guard targets.contains(slot) else { throw .unknownSlot }
            guard seen.insert(slot).inserted else { throw .duplicateSlot }
            guard let recipe = request.candidates.first(where: { WebText.same($0.a, suggestion.a) }) else {
                throw .unknownRecipe
            }
            guard SlotEligibility.fits(title: recipe.title, tags: recipe.tags, meal: suggestion.slot) else {
                throw .unsuitable
            }
            let reason = capped(WebText.trim(suggestion.reason ?? ""), maxReason)
            meals.append(Meal(
                day: day, slot: meal, a: recipe.a, title: recipe.title, reason: reason.isEmpty ? nil : reason
            ))
        }
        return inOrder(meals)
    }

    /// Monday first, and meals in the order of the day.
    private static func inOrder(_ meals: [Meal]) -> [Meal] {
        MealPlanDayKey.allCases.flatMap { day in
            MealSlotKey.allCases.compactMap { slot in meals.first { $0.day == day && $0.slot == slot } }
        }
    }

    // MARK: - What's typed in the form

    static func avoided(_ typed: String) -> [String] {
        Array(
            typed.unicodeScalars.split { ",;\n".unicodeScalars.contains($0) }
                .map { WebText.trim(String($0)) }.filter { !$0.isEmpty }.prefix(maxAvoided)
        )
    }

    /// Blank, zero, too large or anything that isn't a number means "not set".
    static func number(_ typed: String) -> Int? {
        // A number pad types the digits of the phone's own language.
        let digits = WebText.trim(typed).unicodeScalars.map { scalar -> String in
            scalar.properties.generalCategory == .decimalNumber
                ? scalar.properties.numericValue.map { String(Int($0)) } ?? "x" : "x"
        }
        guard let value = Int32(digits.joined()), value > 0 else { return nil }
        return Int(value)
    }

    /// At most `limit` UTF-16 units, which is how web and Android count, without
    /// cutting a character in half.
    static func capped(_ text: String, _ limit: Int) -> String {
        guard text.utf16.count > limit else { return text }
        var used = 0
        return String(text.prefix { character in
            used += character.utf16.count
            return used <= limit
        })
    }
}
