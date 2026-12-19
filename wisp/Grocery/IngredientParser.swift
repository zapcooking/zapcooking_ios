import Foundation

/// Port of web `src/lib/utils/ingredientParser.ts` and Android
/// `mealplan/IngredientParser.kt`. Web wins, quirks included: `2 cups` becomes
/// `2 cup`, and `eggs, beaten` keeps its suffix. `ingredient-parser.vectors.json`
/// fixes the behavior, so change it there and in all three apps together.
nonisolated enum IngredientParser {

    struct ParsedIngredient: Equatable {
        let name: String
        let quantity: String
        let category: String
        let originalText: String
    }

    static func parse(_ text: String) -> ParsedIngredient {
        let originalText = WebText.trim(text)
        var working = originalText
        if let note = trailingNote.firstMatch(in: working, range: working.fullRange) {
            working = WebText.trim((working as NSString).substring(to: note.range.location))
        }

        let scalars = working.unicodeScalars
        if let comma = scalars.firstIndex(of: ","), comma > scalars.startIndex {
            let after = WebText.lowercase(WebText.trim(String(scalars[scalars.index(after: comma)...])))
            if prepWords.contains(where: { WebText.hasPrefix(after, $0) }) {
                working = WebText.trim(String(scalars[..<comma]))
            }
        }

        var quantity = ""
        var name = working
        // Web's second pattern needs everything its first one does, so it can't add a match.
        if let match = quantityPattern.firstMatch(in: working, range: working.fullRange) {
            let source = working as NSString
            quantity = WebText.trim(source.substring(with: match.range(at: 1)))
            if match.range(at: 2).location != NSNotFound {
                quantity += " " + WebText.trim(source.substring(with: match.range(at: 2)))
            }
            name = WebText.trim(source.substring(from: match.range.length))
        }

        if let article = leadingArticle.firstMatch(in: name, range: name.fullRange) {
            name = WebText.trim((name as NSString).substring(from: article.range.length))
        }
        if name.isEmpty {
            name = originalText
            quantity = ""
        }
        return ParsedIngredient(name: name, quantity: quantity, category: category(for: name), originalText: originalText)
    }

    /// The lines of a recipe's `## Ingredients` section, without bullets or numbers.
    static func ingredientLines(in markdown: String) -> [String] {
        guard let header = sectionHeader.firstMatch(in: markdown, range: markdown.fullRange) else { return [] }
        let source = markdown as NSString
        let start = header.range.location + header.range.length
        let next = source.range(of: "\n## ", options: .literal,
                                range: NSRange(location: start, length: source.length - start))
        let end = next.location == NSNotFound ? source.length : next.location
        let section = source.substring(with: NSRange(location: start, length: end - start))

        return WebText.lines(section).compactMap { line in
            let line = WebText.trim(line)
            if line.isEmpty || WebText.hasPrefix(line, "#") { return nil }
            if WebText.hasPrefix(line, "**") && WebText.hasSuffix(line, "**") { return nil }

            let ingredient: String
            if WebText.hasPrefix(line, "- ") || WebText.hasPrefix(line, "* ") {
                ingredient = WebText.trim(String(line.unicodeScalars.dropFirst(2)))
            } else if let number = listNumber.firstMatch(in: line, range: line.fullRange) {
                ingredient = WebText.trim((line as NSString).substring(from: number.range.length))
            } else if subheading.firstMatch(in: line, range: line.fullRange) != nil {
                return nil
            } else {
                ingredient = line
            }
            return ingredient.isEmpty ? nil : ingredient
        }
    }

    static func ingredients(in markdown: String) -> [ParsedIngredient] { ingredientLines(in: markdown).map(parse) }

    static func normalizeFractions(_ text: String) -> String {
        var result = ""
        for scalar in text.unicodeScalars {
            if let ascii = fractions[scalar] { result += ascii } else { result.unicodeScalars.append(scalar) }
        }
        return result
    }

    /// The first list with a keyword anywhere in the name wins, so `pepper` is produce.
    static func category(for name: String) -> String {
        let name = WebText.lowercase(name)
        return keywords.first { $0.words.contains { WebText.contains(name, $0) } }?.category ?? "other"
    }

    // MARK: - Patterns

    private static let space = WebText.whitespaceClass
    private static let number =
        "(?:[0-9]+(?:\(space)|-))?(?:[0-9]+/[0-9]+|[½⅓⅔¼¾⅕⅖⅗⅘⅙⅚⅛⅜⅝⅞]|[0-9]+(?:\\.[0-9]+)?)"

    private static let quantityPattern = regex(
        "^\(space)*(\(number))\(space)*(?:(\(units.map(anyCase).joined(separator: "|")))\(anyCase("s"))?\\.?)?\(space)+"
    )
    private static let trailingNote = regex("\(space)*\\([^)]*\\)\(space)*\\z")
    private static let leadingArticle = regex("^(?:\(["the", "a", "an"].map(anyCase).joined(separator: "|")))\(space)+")
    private static let sectionHeader = regex("## \(anyCase("ingredients"))\(space)*\\n")
    private static let listNumber = regex("^[0-9]+\\.\(space)+")
    private static let subheading = regex("^[A-Z][a-z]+:\\z")

    private static func regex(_ pattern: String) -> NSRegularExpression {
        // Fixed patterns, all built by the tests.
        try! NSRegularExpression(pattern: pattern)
    }

    /// `cup` as `[cC][uU][pP]`. The case-insensitive option would also match letters
    /// web doesn't, such as `ſ` for `s`.
    private static func anyCase(_ word: String) -> String {
        word.map { "[\($0.lowercased())\($0.uppercased())]" }.joined()
    }

    // MARK: - Word lists

    /// The order matters: a singular comes before its plural, and the pattern's
    /// optional `s` then swallows the plural.
    private static let units = [
        "cup", "cups", "c",
        "tablespoon", "tablespoons", "tbsp", "tbs", "tb",
        "teaspoon", "teaspoons", "tsp", "ts",
        "ounce", "ounces", "oz",
        "pound", "pounds", "lb", "lbs",
        "gram", "grams", "g",
        "kilogram", "kilograms", "kg",
        "milliliter", "milliliters", "ml",
        "liter", "liters", "l",
        "quart", "quarts", "qt",
        "pint", "pints", "pt",
        "gallon", "gallons", "gal",
        "piece", "pieces", "pc", "pcs",
        "slice", "slices",
        "can", "cans",
        "jar", "jars",
        "package", "packages", "pkg",
        "bunch", "bunches",
        "head", "heads",
        "clove", "cloves",
        "stalk", "stalks",
        "sprig", "sprigs",
        "pinch", "pinches",
        "dash", "dashes",
        "stick", "sticks",
        "large", "medium", "small",
    ]

    private static let prepWords = [
        "diced", "chopped", "minced", "sliced", "cubed", "grated", "shredded",
        "melted", "softened", "room temperature", "divided", "optional",
        "to taste", "or more", "or less", "packed", "sifted", "peeled",
    ]

    /// In the order they're checked, which isn't the order categories are shown in.
    private static let keywords: [(category: String, words: [String])] = [
        ("produce", [
            "apple", "banana", "orange", "lemon", "lime", "grape", "berry", "strawberry",
            "blueberry", "raspberry", "mango", "pineapple", "watermelon", "melon",
            "lettuce", "spinach", "kale", "cabbage", "broccoli", "cauliflower",
            "carrot", "celery", "cucumber", "tomato", "pepper", "onion", "garlic",
            "potato", "sweet potato", "squash", "zucchini", "mushroom", "avocado",
            "herb", "basil", "cilantro", "parsley", "mint", "fruit", "vegetable",
        ]),
        ("protein", [
            "chicken", "beef", "pork", "lamb", "turkey", "duck", "meat",
            "fish", "salmon", "tuna", "shrimp", "crab", "lobster", "seafood",
            "egg", "tofu", "tempeh", "seitan", "bacon", "sausage", "ham",
        ]),
        ("dairy", [
            "milk", "cream", "butter", "cheese", "yogurt", "sour cream",
            "cottage cheese", "cream cheese", "whipped cream", "half and half",
        ]),
        ("frozen", ["frozen", "ice cream", "popsicle", "sorbet", "gelato"]),
        ("pantry", [
            "flour", "sugar", "salt", "pepper", "oil", "vinegar", "spice",
            "rice", "pasta", "noodle", "bread", "cereal", "oat", "bean", "lentil",
            "can", "canned", "sauce", "broth", "stock", "honey", "syrup",
            "nut", "almond", "peanut", "walnut", "seed", "chocolate", "cocoa",
        ]),
    ]

    private static let fractions: [Unicode.Scalar: String] = [
        "½": "1/2", "⅓": "1/3", "⅔": "2/3", "¼": "1/4", "¾": "3/4",
        "⅕": "1/5", "⅖": "2/5", "⅗": "3/5", "⅘": "4/5", "⅙": "1/6", "⅚": "5/6",
        "⅛": "1/8", "⅜": "3/8", "⅝": "5/8", "⅞": "7/8",
    ]
}

nonisolated private extension String {
    var fullRange: NSRange { NSRange(location: 0, length: (self as NSString).length) }
}
