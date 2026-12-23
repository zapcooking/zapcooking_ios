import Foundation
import Testing
@testable import wisp

/// Recipes between the newest page and the ones already on the phone.
/// 500 recipes, newest first. The newest 250 are new, 200 of them by one author.
@MainActor
struct RecipeFeedGapTests {

    static let archive = String(repeating: "e", count: 64)

    static func recipe(_ index: Int) -> NostrEvent {
        NostrEvent(
            id: String(format: "%064x", index + 1),
            pubkey: index < 250 && index % 5 != 0 ? archive : String(format: "%064x", index % 37 + 1),
            kind: RecipeParser.recipeKind,
            createdAt: 1_000_000 - index,
            tags: [["d", "r\(index)"], ["t", "zapcooking"], ["title", "Recipe \(index)"]],
            content: "## Ingredients\n\n- flour\n\n## Directions\n\n1. Mix.",
            sig: String(repeating: "0", count: 128)
        )
    }

    private let all = (0..<500).map(recipe)

    private func tab(stored: [NostrEvent]) -> (RecipeFeedViewModel, RecipeRepository) {
        let all = all
        let repo = RecipeRepository(
            relays: [], isMuted: { _ in false }, isReported: { _ in false }, seedCache: { stored },
            fetchFeed: { filter in
                Array(all.filter { $0.createdAt <= filter.until ?? .max }.prefix(filter.limit ?? 50))
            }
        )
        return (RecipeFeedViewModel(repository: repo), repo)
    }

    private func idle(_ vm: RecipeFeedViewModel, _ repo: RecipeRepository) async {
        while true {
            let task = vm.settling
            await task?.value
            if vm.settling == task, !repo.isLoading { return }
        }
    }

    /// Scroll to the end until nothing more appears.
    private func scrollThrough(_ vm: RecipeFeedViewModel, _ repo: RecipeRepository) async {
        var onScreen: [NostrEvent] = []
        var count = -1
        while count != vm.events.count {
            count = vm.events.count
            onScreen.forEach(vm.tileDisappeared)
            onScreen = vm.events.suffix(4)
            onScreen.forEach(vm.tileAppeared)
            await idle(vm, repo)
        }
    }

    private func missing(_ vm: RecipeFeedViewModel) -> Int {
        Set(all.map(\.id)).subtracting(vm.events.map(\.id)).count
    }

    @Test func firstLoadOverStoredRecipes_skipsNothing() async {
        let (vm, repo) = tab(stored: Array(all[250..<400]))
        vm.start()
        await idle(vm, repo)
        await scrollThrough(vm, repo)
        #expect(missing(vm) == 0)
        #expect(vm.events.count == 500)
    }

    @Test func refreshOverStoredRecipes_skipsNothing() async {
        let (vm, repo) = tab(stored: [])
        repo.ingest(Array(all[250..<400]))
        await vm.refresh()
        await idle(vm, repo)
        await scrollThrough(vm, repo)
        #expect(missing(vm) == 0)
    }

    @Test func oldRecipeOpenedFromALink_doesNotMoveLoadMore() async {
        let (vm, repo) = tab(stored: [])
        vm.start()
        await idle(vm, repo)
        repo.ingest([all[450]])
        await scrollThrough(vm, repo)
        #expect(missing(vm) == 0)
    }

    /// Nothing new came back, but older recipes are still to come. No card appears
    /// to ask for them, and the held ones mustn't be released yet.
    @Test func pageOfRecipesWeHad_isNotTheEnd() async {
        let (vm, repo) = tab(stored: [])
        vm.start()
        await idle(vm, repo)
        // Recipes 100 to 349 turn up some other way.
        repo.ingest(Array(all[100..<350]))
        await scrollThrough(vm, repo)
        #expect(missing(vm) == 0)
    }
}
