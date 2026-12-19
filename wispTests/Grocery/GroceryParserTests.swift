import CryptoKit
import Foundation
import Testing
@testable import wisp

struct GroceryFixtureChecksumTests {
    /// The same files web and Android use. A mismatch means the copy drifted.
    @Test(arguments: [
        ("grocery-list.vectors", "e95d042007ca6f2f81638b4aa30ed16149336a9df915505504a3d4ef3724001c"),
        ("grocery-generation.vectors", "090faff2b486886c0c14fe83e3a4fe48f2b3de8ddff375f18f1e5c1d125508d0"),
        ("ingredient-parser.vectors", "cc7e0ecae3ee8fac51e3ce46502fc758a30c9022b6a3f3765d49c42914b3ab81"),
    ])
    func fixtureMatchesSharedChecksum(name: String, expected: String) throws {
        let digest = SHA256.hash(data: try MealPlanFixtures.data(name))
        #expect(digest.map { String(format: "%02x", $0) }.joined() == expected)
    }
}

struct IngredientParserTests {

    private func cases(_ section: String, count: Int) throws -> [MealPlanJSON] {
        let cases = try #require(MealPlanFixtures.load("ingredient-parser.vectors")[section]).items
        #expect(cases.count == count)
        return cases
    }

    private func fields(_ parsed: IngredientParser.ParsedIngredient) -> MealPlanJSON {
        .object(["name": .string(parsed.name), "quantity": .string(parsed.quantity),
                 "category": .string(parsed.category), "originalText": .string(parsed.originalText)])
    }

    private func bytes(_ texts: [String]) -> [[UInt8]] { texts.map(WebText.key) }

    // MARK: - Shared vectors

    @Test func parsesOneLine() throws {
        for c in try cases("parseIngredient", count: 11) {
            let input = try #require(c["input"]?.stringValue)
            #expect(fields(IngredientParser.parse(input)) == c["expected"], "\(input)")
        }
    }

    @Test func findsARecipesLines() throws {
        for c in try cases("extractIngredientsFromRecipe", count: 2) {
            let input = try #require(c["input"]?.stringValue)
            #expect(IngredientParser.ingredientLines(in: input) == c["expected"]?.items.compactMap(\.stringValue))
        }
    }

    @Test func parsesARecipe() throws {
        for c in try cases("parseIngredientsFromRecipe", count: 1) {
            let input = try #require(c["input"]?.stringValue)
            #expect(IngredientParser.ingredients(in: input).map(fields) == c["expected"]?.items)
        }
    }

    @Test func normalizesFractions() throws {
        for c in try cases("normalizeFraction", count: 1) {
            let input = try #require(c["input"]?.stringValue)
            #expect(IngredientParser.normalizeFractions(input) == c["expected"]?.stringValue)
        }
    }

    // MARK: - F8: text Swift would treat differently. Expected values are web's.

    @Test(arguments: [
        ("٣ cups flour", "", "٣ cups flour", "pantry"),
        ("2\u{A0}cups\u{2009}flour", "2 cup", "flour", "pantry"),
        ("\u{FEFF}2 cups\u{0B}flour\u{3000}", "2 cup", "flour", "pantry"),
        ("2 cups\u{85}flour", "2", "cups\u{85}flour", "pantry"),
        ("2 tb\u{17F}p oil", "2", "tb\u{17F}p oil", "pantry"),
        ("1 \u{212A}g beef", "1", "\u{212A}g beef", "protein"),
        ("1 caf\u{E9} latte", "1", "caf\u{E9} latte", "other"),
        ("1 cafe\u{301} latte", "1", "cafe\u{301} latte", "other"),
        ("1 nut\u{303}", "1", "nut\u{303}", "pantry"),
        ("2 onions\u{301}, \u{A0}diced", "2", "onions\u{301}", "produce"),
    ])
    func textMatchesWeb(input: String, quantity: String, name: String, category: String) {
        let parsed = IngredientParser.parse(input)
        #expect(bytes([parsed.quantity, parsed.name, parsed.category]) == bytes([quantity, name, category]))
    }

    @Test(arguments: [
        ("## INGREDIENTS \r\n\r\n- 2 eggs\r\n* milk\r\n\r\n## Directions\r\n- no", ["2 eggs", "milk"]),
        ("## Ingredients\n-\u{301} a\n٣. b\n3.\u{A0}c\nSauce:\n", ["-\u{301} a", "٣. b", "c"]),
        ("## ingredient\u{17F}\n- 2 eggs", []),
        // Web's quirk: with nothing under the heading it reads on to the next one.
        ("## Ingredients\n\n## Directions\n1. Mix.\n\n## Notes\n- no", ["Mix."]),
    ])
    func linesMatchWeb(markdown: String, expected: [String]) {
        #expect(bytes(IngredientParser.ingredientLines(in: markdown)) == bytes(expected))
    }
}
