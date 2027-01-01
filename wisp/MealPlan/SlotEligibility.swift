import Foundation

/// Which meals a recipe suits. Port of web `slotEligibility.ts` and Android
/// `mealplan/SlotEligibility.kt`.
///
/// Breakfast and snack need a sign that the recipe fits. Lunch and dinner take
/// anything. `mealplan-eligibility.vectors.json` fixes the rules, quirks included, so
/// change them there and in all three apps together.
nonisolated enum SlotEligibility {

    private static let breakfastTags = ["breakfast", "brunch"]
    private static let breakfastPhrases = [
        "breakfast", "brunch", "omelet", "omelette", "frittata", "pancake", "pancakes", "waffle", "waffles",
        "french toast", "oatmeal", "overnight oats", "porridge", "granola", "yogurt", "parfait", "smoothie",
        "breakfast sandwich", "breakfast burrito", "hash brown", "hashbrowns", "hash browns", "muffin", "muffins",
        "bagel", "bagels", "cereal", "muesli", "shakshuka", "eggs benedict", "scrambled eggs", "fried eggs",
        "poached eggs", "avocado toast", "crepe", "crepes", "scone", "scones", "acai",
    ]
    private static let breakfastWords = ["eggs", "oats", "hash"]
    private static let snackTags = ["snack", "snacks"]
    private static let snackPhrases = [
        "snack", "snacks", "bites", "energy ball", "energy balls", "granola bar", "protein bar", "trail mix",
        "popcorn", "hummus",
    ]

    /// `meal` is a string because it can come from the server. An unknown one fits nothing.
    static func fits(title: String, tags: [String], meal: String) -> Bool {
        switch meal {
        case "lunch", "dinner":
            return true
        case "breakfast":
            return hasTag(tags, breakfastTags) || hasPhrase(title, breakfastPhrases)
                || normalize(title).split(separator: " ").contains { breakfastWords.contains(String($0)) }
        case "snack":
            return hasTag(tags, snackTags) || hasPhrase(title, snackPhrases)
        default:
            return false
        }
    }

    static func meals(title: String, tags: [String]) -> [MealSlotKey] {
        MealSlotKey.allCases.filter { fits(title: title, tags: tags, meal: $0.rawValue) }
    }

    /// Whether a recipe can fill any of `meals`. No meals means no restriction.
    static func fitsAny(title: String, tags: [String], meals: [String]) -> Bool {
        meals.isEmpty || meals.contains { fits(title: title, tags: tags, meal: $0) }
    }

    /// Nil when every meal was filled, or none was.
    static func coverageMessage(_ meals: [String], found: Int, requested: Int) -> String? {
        guard found < requested, found > 0 else { return nil }
        let recipes = found == 1 ? "recipe" : "recipes"
        if meals == ["breakfast"] || meals == ["snack"] {
            return "Cheffy found \(found) \(meals[0]) \(recipes) that match your preferences. Try broadening your preferences to fill the rest of the week."
        }
        return "Cheffy found \(found) matching \(recipes) — some slots were left empty rather than filled with a poor match."
    }

    static func noneMessage(_ meals: [String]) -> String {
        switch meals {
        case ["breakfast"]:
            "Cheffy could not find breakfast or brunch recipes that match your preferences. Try another source, or add breakfast recipes."
        case ["snack"]:
            "Cheffy could not find snack recipes that match your preferences. Try another source, or loosen the filters."
        default:
            "Could not find enough matching recipes. Try another source, or loosen the time and ingredient filters."
        }
    }

    // MARK: - Matching

    /// `zapcooking-breakfast` becomes `zapcooking breakfast`.
    private static func normalize(_ text: String) -> String {
        let spaced = WebText.lowercase(text).unicodeScalars.split { WebText.whitespace.contains($0) || "_/-".unicodeScalars.contains($0) }
        return spaced.map { String($0) }.joined(separator: " ")
    }

    private static func hasTag(_ tags: [String], _ words: [String]) -> Bool {
        tags.contains { tag in
            let tag = normalize(tag)
            return words.contains { WebText.contains(tag, $0) }
        }
    }

    /// At the start of a word: "Muffins" matches "muffin".
    private static func hasPhrase(_ title: String, _ phrases: [String]) -> Bool {
        let title = " " + normalize(title)
        return phrases.contains { WebText.contains(title, " " + $0) }
    }
}
