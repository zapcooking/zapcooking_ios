import Foundation
import Testing
@testable import wisp

struct GroceryGenerationTests {

    private func cases(_ section: String, count: Int) throws -> [MealPlanJSON] {
        let cases = try #require(MealPlanFixtures.load("grocery-generation.vectors")[section]).items
        #expect(cases.count == count)
        return cases
    }

    private func plan(_ days: MealPlanJSON?, version: Int64 = 1) throws -> MealPlan {
        let raw = MealPlanJSON.object(["days": try #require(days), "schemaVersion": .int(version)])
        guard case .ok(let plan) = MealPlanSchema.validate(raw, weekId: "2026-W29") else {
            Issue.record("expected a plan")
            throw CancellationError()
        }
        return plan
    }

    private func dinner(_ a: String, title: String? = nil) throws -> MealPlan {
        PlannerMutations.setSlot(MealPlanSchema.empty(weekId: "2026-W29"), .mon, .dinner,
                                 to: PlannerMutations.recipeSlot(a: a, title: title))
    }

    // MARK: - Shared vectors

    @Test func collectsAWeeksRecipes() throws {
        for c in try cases("collectWeekRecipeSlots", count: 2) {
            let recipes = try GroceryGeneration.recipes(in: plan(c["days"]))
            let expected = c["expected"]
            #expect(recipes.addresses == expected?["aTags"]?.items.compactMap(\.stringValue))
            #expect(recipes.textCount == expected?["textCount"]?.secondsValue)
            #expect(recipes.recipeSlotCount == expected?["recipeSlotCount"]?.secondsValue)
        }
    }

    @Test func dropsExactRepeats() throws {
        for c in try cases("dedupeIngredients", count: 3) {
            let rows = try #require(c["rows"]).items.map {
                GroceryGeneration.Row(
                    ingredient: .init(name: $0["name"]?.stringValue ?? "", quantity: $0["quantity"]?.stringValue ?? "",
                                      category: "other", originalText: ""),
                    recipeId: $0["recipeId"]?.stringValue ?? ""
                )
            }
            let result = GroceryGeneration.deduplicated(rows)
            #expect(result.count == c["expectedLength"]?.secondsValue)
            if let first = c["expectedFirstRecipeId"]?.stringValue { #expect(result.first?.recipeId == first) }
        }
    }

    @Test func namesTheList() throws {
        for c in try cases("groceryListTitle", count: 1) {
            #expect(GroceryGeneration.title(for: try #require(c["weekId"]?.stringValue)) == c["expected"]?.stringValue)
        }
        #expect(GroceryGeneration.title(for: "junk") == nil)
    }

    // MARK: - G4: which weeks

    @Test func onlyAConfirmedWeekCanMakeAList() throws {
        let week = try dinner("30023:p:a")
        let newer = try plan(.object(week.days), version: 2)
        #expect(GroceryGeneration.recipes(in: .loaded(week))?.addresses == ["30023:p:a"])
        // Nothing planned: the button shows, but can't be used.
        #expect(GroceryGeneration.recipes(in: .empty(MealPlanSchema.empty(weekId: "2026-W29")))?.addresses == [])
        for state in [nil, .loading, .notConfirmed(week), .notConfirmed(nil), .decryptFailed("x"), .loaded(newer)] as [PlannerWeekState?] {
            #expect(GroceryGeneration.recipes(in: state) == nil)
        }
    }

    // MARK: - Making it

    @Test func oneListHoldsEveryLinkAndItem() throws {
        let outcome = GroceryGeneration.makeList(title: "T", recipes: [
            .init(address: "30023:p:curry:v2", lines: ["1 cup rice", "2 tbsp olive oil"]),
            .init(address: "30023:p:gone", lines: nil),
            .init(address: "30023:p:salad", lines: ["2 tbsp Olive Oil", "1 tbsp olive oil"]),
            .init(address: "30023:p:plain", lines: []),
        ], now: 7)
        guard case .list(let list) = outcome else {
            Issue.record("expected a list")
            return
        }
        #expect(list.recipeLinks == ["30023:p:curry:v2", "30023:p:salad", "30023:p:plain"])
        #expect(list.items.map(\.name) == ["rice", "olive oil", "olive oil"])
        #expect(list.items.map(\.quantity) == ["1 cup", "2 tbsp", "1 tbsp"])
        #expect(list.items.map(\.recipeId) == ["30023:p:curry:v2", "30023:p:curry:v2", "30023:p:salad"])
        #expect(Set(list.items.map(\.id)).count == 3)
        #expect(list.items.allSatisfy { $0.addedAt == 7 && !$0.checked })
        #expect(list.json["sourceWeekId"] == nil)
    }

    @Test func nothingIsMadeWithoutIngredients() {
        #expect(GroceryGeneration.makeList(title: "T", recipes: []) == .noRecipeLoaded)
        #expect(GroceryGeneration.makeList(title: "T", recipes: [.init(address: "a", lines: nil)]) == .noRecipeLoaded)
        #expect(GroceryGeneration.makeList(title: "T", recipes: [.init(address: "a", lines: [])]) == .noIngredients)
    }

    @Test func aMissingRecipeIsNamed() throws {
        #expect(try GroceryGeneration.name(of: "30023:p:a:b", in: dinner("30023:p:a:b", title: "Soup")) == "Soup")
        #expect(try GroceryGeneration.name(of: "30023:p:a:b", in: dinner("30023:p:a:b")) == "a:b")
        #expect(try GroceryGeneration.name(of: "30023:p:a:b", in: dinner("30023:p:a:b", title: " ")) == "a:b")
        #expect(try GroceryGeneration.name(of: "30023:p:", in: dinner("30023:p:")) == "30023:p:")
    }
}
