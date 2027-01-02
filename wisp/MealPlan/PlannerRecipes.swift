import Foundation

/// A recipe as the planner shows it. `address` is what a meal stores in its `a`
/// field: `kind:pubkey:d-tag`.
struct PlannerRecipe: Identifiable, Equatable {
    let address: String
    let title: String
    let image: String?
    var id: String { address }

    /// The recipe address in a meal, or nil for a text meal.
    nonisolated static func address(of entry: MealPlanJSON.Object?) -> String? {
        guard let entry, entry["type"]?.stringValue == "recipe" else { return nil }
        return entry["a"]?.stringValue
    }

    /// What a meal says without looking anything up.
    nonisolated static func title(of entry: MealPlanJSON.Object) -> String? {
        if entry["type"]?.stringValue == "text" { return entry["text"]?.stringValue }
        return entry["title"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 } ?? "Recipe"
    }

    /// The recipe if it's already in memory, without touching the network.
    static func held(_ address: String, in recipes: RecipeRepository) -> PlannerRecipe? {
        guard let parts = parse(address) else { return nil }
        return recipes.cached(author: parts.pubkey, dTag: parts.dTag).map { PlannerRecipe(address, $0) }
    }

    /// It's in the meal plan, so it has to be there offline too.
    static func keepOnPhone(_ address: String, in recipes: RecipeRepository) async {
        guard let parts = parse(address), let event = recipes.cached(author: parts.pubkey, dTag: parts.dTag) else { return }
        await EventStore.shared.keep(id: event.id)
    }

    static func find(_ address: String, in recipes: RecipeRepository) async -> PlannerRecipe? {
        guard let parts = parse(address) else { return nil }
        return await recipes.requestRecipe(author: parts.pubkey, dTag: parts.dTag).map { PlannerRecipe(address, $0) }
    }

    private static func parse(_ address: String) -> (kind: Int, pubkey: String, dTag: String)? {
        guard let parts = RecipeBookmarkRepository.parseCoordinate(address),
              parts.kind == RecipeParser.recipeKind else { return nil }
        return parts
    }

    init(address: String, title: String, image: String? = nil) {
        self.address = address
        self.title = title
        self.image = image
    }

    init(_ address: String, _ event: NostrEvent) {
        let recipe = RecipeFormats.forEvent(event)?.parse(event)
        let title = recipe?.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        self.init(
            address: address,
            title: title.isEmpty ? RecipePickerLogic.titleFallback(address) : title,
            image: recipe?.image
        )
    }
}

/// Port of Android `mealplan/RecipePickerLogic.kt`.
enum RecipePickerLogic {

    enum Content: Equatable {
        case loading
        case rows([PlannerRecipe])
        case noMatch(String)
        /// Nothing there, and that's known.
        case empty
        case failed
    }

    /// Addresses of the recipes `pubkey` saved, across all lists, in first-seen
    /// order. Lists another account signed are left out, whoever is active.
    static func savedAddresses(_ lists: [RecipeBookmarkRepository.CookbookList], by pubkey: String) -> [String] {
        var seen = Set<String>()
        return lists.filter { $0.event.pubkey == pubkey }.flatMap(\.coordinates)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && !HiddenRecipes.isHidden(coordinate: $0) && seen.insert($0).inserted }
    }

    /// `isKnown` is whether enough relays answered to say nothing is there.
    static func content(_ rows: [PlannerRecipe], query: String, isLoading: Bool, isKnown: Bool) -> Content {
        if rows.isEmpty { return isLoading ? .loading : isKnown ? .empty : .failed }
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return .rows(rows) }
        let matches = rows.filter { $0.title.localizedCaseInsensitiveContains(query) }
        return matches.isEmpty ? .noMatch(query) : .rows(matches)
    }

    /// The name of a recipe that can't be found: the last part of its address. It
    /// stays in the list, because it can still be planned.
    nonisolated static func titleFallback(_ address: String) -> String {
        RecipeBookmarkRepository.parseCoordinate(address)?.dTag ?? address
    }

    /// The title is saved with the meal, so the week is readable offline.
    static func entry(_ recipe: PlannerRecipe) -> MealPlanJSON.Object {
        PlannerMutations.recipeSlot(a: recipe.address, title: recipe.title)
    }
}
