import Foundation
import Testing
@testable import wisp

/// The author limit in the Recipes grid: the order itself, then the tab's
/// behaviour over a made-up catalog. Hermetic: no test opens a socket.
@MainActor
struct RecipeFeedSpreadTests {

    // MARK: - The order

    private struct Card: Equatable {
        let id: Int
        let author: String
    }

    /// Newest first; `who` names each card's author.
    private func cards(_ count: Int, who: (Int) -> String) -> [Card] {
        (0..<count).map { Card(id: $0, author: who($0)) }
    }

    /// 230 of 500 by one author, in runs, the rest by 60 others.
    private var archiveHeavy: [Card] {
        cards(500) { $0 % 50 < 23 ? "archive" : "cook-\($0 % 61)" }
    }

    private func arrange(_ ranked: [Card], after shown: [Card] = [], release: Bool = false) -> (cards: [Card], held: [Card]) {
        RecipeFeedSpread.arrange(ranked, after: shown, author: \.author, releaseHeld: release)
    }

    /// The most cards any one author has in each full block of 20.
    private func worst(_ cards: [Card]) -> [Int] {
        stride(from: 0, to: cards.count, by: 20).map { start in
            Dictionary(grouping: cards[start..<min(start + 20, cards.count)], by: \.author).values.map(\.count).max() ?? 0
        }
    }

    @Test func limitIsFourPerTwenty() {
        #expect(RecipeFeedSpread.perAuthor == 4)
        #expect(RecipeFeedSpread.block == 20)
    }

    @Test func archiveHeavyBatch_keepsTheLimitInEveryBlock() {
        let result = arrange(archiveHeavy)
        #expect(result.cards.count > 200)
        #expect(worst(result.cards).allSatisfy { $0 <= 4 })
        #expect(worst(result.cards).prefix(10).allSatisfy { $0 == 4 })
        #expect((result.cards + result.held).sorted { $0.id < $1.id } == archiveHeavy)
    }

    @Test func mixedBatch_isLeftInRankingOrder() {
        let mixed = cards(120) { "cook-\($0 % 12)" }
        let result = arrange(mixed)
        #expect(result.cards == mixed)
        #expect(result.held.isEmpty)
    }

    /// The limit is a per-block one: the card over it leads the next block.
    @Test func overTheLimit_movesToTheNextBlockAheadOfWhatItOutranks() {
        let ranked = cards(40) { $0 < 6 ? "a" : "cook-\($0)" }
        let result = arrange(ranked)
        #expect(result.cards.prefix(20).map(\.id) == [0, 1, 2, 3] + Array(6..<22))
        #expect(result.cards.dropFirst(20).map(\.id) == [4, 5] + Array(22..<40))
    }

    @Test func release_addsTheHeldInRankingOrder() {
        let ranked = cards(12) { $0 < 10 ? "a" : "b" }
        let held = arrange(ranked)
        #expect(held.cards.map(\.id) == [0, 1, 2, 3, 10, 11])
        #expect(held.held.map(\.id) == Array(4..<10))
        #expect(arrange(ranked, release: true).cards.map(\.id) == [0, 1, 2, 3, 10, 11] + Array(4..<10))
    }

    @Test(arguments: [1, 5, 7, 20, 50]) func anyPageSize_givesTheSameOrder(size: Int) {
        let ranked = archiveHeavy
        var order = RecipeFeedOrder<Card>(key: { "\($0.id)" }, author: \.author)
        var loaded = 0
        while loaded < ranked.count {
            loaded = min(loaded + size, ranked.count)
            let before = order.cards
            order.keepShown(Array(ranked.prefix(loaded)))
            #expect(Array(order.cards.prefix(before.count)) == before)
        }
        order.keepShown(ranked, releaseHeld: true)
        #expect(order.cards == arrange(ranked, release: true).cards)
        #expect(order.cards.count == 500)
        #expect(Set(order.cards.map(\.id)).count == 500)
    }

    /// An older page can rank above cards already on screen. They don't move.
    @Test func keepShown_doesNotInsertAbove() {
        var order = RecipeFeedOrder<Card>(key: { "\($0.id)" }, author: \.author)
        let first = cards(30) { "cook-\($0)" }.filter { $0.id != 3 }
        order.arrangeFromTop(first)
        order.keepShown(cards(30) { "cook-\($0)" })
        #expect(order.cards == first + [Card(id: 3, author: "cook-3")])
    }

    @Test func removedCard_closesTheGapWithinTheLimit() {
        var order = RecipeFeedOrder<Card>(key: { "\($0.id)" }, author: \.author)
        // "a" ends the first block and starts the second.
        let ranked = cards(60) { (16..<24).contains($0) ? "a" : "cook-\($0)" }
        order.arrangeFromTop(ranked)
        #expect(order.cards == ranked)
        let left = Array(ranked.dropFirst(2))
        order.keepShown(left)
        #expect(worst(order.cards).allSatisfy { $0 <= 4 })
        #expect(order.cards.sorted { $0.id < $1.id } == left)
        #expect(order.held.isEmpty)
    }

    // MARK: - The tab

    private static let archive = String(repeating: "e", count: 64)

    private func recipe(_ index: Int, by author: String, name: String = "Recipe") -> NostrEvent {
        NostrEvent(
            id: String(format: "%064x", index + 1),
            pubkey: author,
            kind: RecipeParser.recipeKind,
            createdAt: 1_000_000 - index,
            tags: [["d", "r\(index)"], ["t", "zapcooking"], ["title", name]],
            content: "## Ingredients\n\n- flour\n\n## Directions\n\n1. Mix.",
            sig: String(repeating: "0", count: 128)
        )
    }

    private func cook(_ number: Int) -> String { String(format: "%064x", number + 1) }

    /// The relays: what they hold, and what they were asked.
    @MainActor
    private final class Catalog {
        var events: [NostrEvent]
        var untils: [Int?] = []
        /// Pages from this one on come back empty, as they do when offline.
        var failFrom = Int.max
        var pageSize = 50

        init(_ events: [NostrEvent]) { self.events = events }

        func page(_ filter: NostrFilter) -> [NostrEvent] {
            untils.append(filter.until)
            guard untils.count <= failFrom else { return [] }
            let older = events.filter { $0.createdAt <= filter.until ?? Int.max }
            return Array(older.sorted { $0.createdAt > $1.createdAt }.prefix(pageSize))
        }
    }

    private func tab(_ catalog: Catalog, muted: Set<String> = []) -> (RecipeFeedViewModel, RecipeRepository) {
        let repo = RecipeRepository(
            relays: [], isMuted: { muted.contains($0) }, isReported: { _ in false },
            fetchFeed: { catalog.page($0) }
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

    /// Scroll so the last `count` cards are on screen, and nothing else is.
    private func scrollToEnd(_ vm: RecipeFeedViewModel, leaving old: inout [NostrEvent]) {
        old.forEach(vm.tileDisappeared)
        old = vm.events.suffix(4)
        old.forEach(vm.tileAppeared)
    }

    private func worstAuthor(_ events: [NostrEvent]) -> [Int] {
        worst(events.enumerated().map { Card(id: $0, author: $1.pubkey) })
    }

    /// The archive's whole batch is the newest page: 4 of it, then a page at a time
    /// until other cooks fill the block, with nothing on screen to trigger it.
    @Test func archiveBatch_fillsTheFirstBlockFromOlderPages() async {
        let catalog = Catalog((0..<400).map { recipe($0, by: $0 < 120 ? Self.archive : cook($0 % 37)) })
        let (vm, repo) = tab(catalog)
        vm.start()
        await idle(vm, repo)

        #expect(vm.events.count >= 20)
        #expect(worstAuthor(vm.events).allSatisfy { $0 <= 4 })
        #expect(vm.events.prefix(20).filter { $0.pubkey == Self.archive }.count == 4)
        #expect(catalog.untils.count == 3)
    }

    /// The end is on screen and the page adds only held recipes, so no new card
    /// appears to ask for the next one.
    @Test func pageOfHeldRecipes_doesNotStallTheFeed() async {
        let catalog = Catalog((0..<300).map { index in
            recipe(index, by: (40..<190).contains(index) ? Self.archive : cook(index % 37))
        })
        let (vm, repo) = tab(catalog)
        vm.start()
        await idle(vm, repo)
        let before = vm.events
        #expect(before.count == 44)

        var onScreen: [NostrEvent] = []
        scrollToEnd(vm, leaving: &onScreen)
        await idle(vm, repo)

        #expect(vm.events.count > before.count)
        #expect(Array(vm.events.prefix(before.count)).map(\.id) == before.map(\.id))
        #expect(worstAuthor(vm.events).allSatisfy { $0 <= 4 })
    }

    @Test func everyRecipeIsShownExactlyOnce() async {
        let all = (0..<500).map { recipe($0, by: $0 % 50 < 23 ? Self.archive : cook($0 % 61)) }
        let catalog = Catalog(all)
        let (vm, repo) = tab(catalog)
        vm.start()
        await idle(vm, repo)
        var onScreen: [NostrEvent] = []
        for _ in 0..<40 {
            let before = vm.events.map(\.id)
            scrollToEnd(vm, leaving: &onScreen)
            await idle(vm, repo)
            #expect(Array(vm.events.map(\.id).prefix(before.count)) == before)
        }
        #expect(vm.events.count == 500)
        #expect(Set(vm.events.map(\.id)) == Set(all.map(\.id)))
        #expect(vm.heldCount == 0)
    }

    /// The list changes with nothing loading. The grid has to hear about it even when
    /// the order was already up to date the last time it was drawn.
    @Test func changeWhileIdle_redrawsTheGrid() async {
        let catalog = Catalog((0..<30).map { recipe($0, by: cook($0)) })
        let (vm, repo) = tab(catalog)
        vm.start()
        await idle(vm, repo)
        #expect(vm.events.count == 30)

        var redraws = 0
        withObservationTracking { _ = vm.events } onChange: { redraws += 1 }
        repo.ingest([recipe(500, by: cook(3))])
        #expect(redraws == 1)
        #expect(vm.events.count == 31)
    }

    @Test func smallCatalog_showsEverything() async {
        let catalog = Catalog((0..<9).map { recipe($0, by: $0 < 7 ? Self.archive : cook($0)) })
        let (vm, repo) = tab(catalog)
        vm.start()
        await idle(vm, repo)
        #expect(vm.events.count == 9)
        #expect(vm.events.prefix(6).filter { $0.pubkey == Self.archive }.count == 4)
        #expect(catalog.untils.count == 2)
    }

    /// Offline after the first page. The held recipes are shown, the next scroll
    /// asks again, and what it brings is spread out once more.
    @Test func failedPage_releasesTheHeldAndCanBeRetried() async {
        let catalog = Catalog((0..<400).map { recipe($0, by: $0 % 4 != 0 ? Self.archive : cook($0 % 37)) })
        catalog.failFrom = 1
        let (vm, repo) = tab(catalog)
        vm.start()
        await idle(vm, repo)
        #expect(vm.events.count == 50)
        #expect(vm.heldCount == 0)
        let released = vm.events.map(\.id)

        catalog.failFrom = .max
        let asked = catalog.untils.count
        var onScreen: [NostrEvent] = []
        scrollToEnd(vm, leaving: &onScreen)
        await idle(vm, repo)
        #expect(catalog.untils.count > asked)
        #expect(vm.events.count > 50)
        #expect(Array(vm.events.map(\.id).prefix(50)) == released)
        #expect(worstAuthor(vm.events).dropFirst(3).allSatisfy { $0 <= 4 })
    }

    /// Only one author anywhere: stop after eight pages and show what there is.
    @Test func firstBlockThatCannotBeFilled_stopsAfterEightPages() async {
        let catalog = Catalog((0..<2_000).map { recipe($0, by: Self.archive) })
        let (vm, repo) = tab(catalog)
        vm.start()
        await idle(vm, repo)
        #expect(catalog.untils.count == 1 + RecipeFeedViewModel.openingPageLimit)
        #expect(vm.heldCount == 0)
        #expect(vm.events.count == repo.recipes.count)
        #expect(vm.events.count > 400)
    }

    @Test func refresh_putsNewRecipesOnTopAndKeepsTheLimit() async {
        let catalog = Catalog((20..<400).map { recipe($0, by: cook($0 % 37)) })
        let (vm, repo) = tab(catalog)
        vm.start()
        await idle(vm, repo)

        catalog.events += (0..<20).map { recipe($0, by: $0 < 15 ? Self.archive : cook($0)) }
        await vm.refresh()
        await idle(vm, repo)
        #expect(vm.events.prefix(4).allSatisfy { $0.pubkey == Self.archive })
        #expect(vm.events.dropFirst(4).first?.id == recipe(15, by: cook(15)).id)
        #expect(worstAuthor(vm.events).allSatisfy { $0 <= 4 })
    }

    /// Nothing new came back, but recipes shown over the limit while offline are
    /// spread out again.
    @Test func refreshWithNothingNew_stillArrangesFromTheTop() async {
        let catalog = Catalog((0..<400).map { recipe($0, by: $0 % 4 != 0 ? Self.archive : cook($0 % 37)) })
        catalog.failFrom = 1
        let (vm, repo) = tab(catalog)
        vm.start()
        await idle(vm, repo)
        #expect(worstAuthor(vm.events).first == 7)

        catalog.failFrom = .max
        await vm.refresh()
        await idle(vm, repo)
        #expect(vm.events.count >= 20)
        #expect(worstAuthor(vm.events).allSatisfy { $0 <= 4 })
    }

    /// A recipe the member has just published still goes to the top.
    @Test func publishedRecipe_goesToTheTop() async {
        let catalog = Catalog((10..<200).map { recipe($0, by: cook($0 % 37)) })
        let (vm, repo) = tab(catalog)
        vm.start()
        await idle(vm, repo)
        _ = vm.events
        repo.ingest([recipe(0, by: cook(99))])
        #expect(vm.events.first?.pubkey == cook(99))
    }

    @Test func sameDisplayName_areTwoAuthors() async {
        let catalog = Catalog((0..<60).map { recipe($0, by: cook($0 % 2 + ($0 < 16 ? 0 : 10 + $0 % 20)), name: "Same name") })
        let (vm, repo) = tab(catalog)
        vm.start()
        await idle(vm, repo)
        let top = vm.events.prefix(8).map(\.pubkey)
        #expect(top.filter { $0 == cook(0) }.count == 4)
        #expect(top.filter { $0 == cook(1) }.count == 4)
    }

    /// The limit counts what is shown: a muted author's recipes take no room.
    @Test func mutedAuthor_takesNoRoom() async {
        let catalog = Catalog((0..<200).map { recipe($0, by: $0 % 2 == 0 ? Self.archive : cook($0 % 37)) })
        let (vm, repo) = tab(catalog, muted: [Self.archive])
        vm.start()
        await idle(vm, repo)
        #expect(!vm.events.isEmpty)
        #expect(vm.events.allSatisfy { $0.pubkey != Self.archive })
        #expect(vm.events.count + vm.heldCount == repo.recipes.count)
    }

    /// Links don't go through the grid: a held recipe opens, and opening it
    /// doesn't change the grid.
    @Test func directLink_opensAHeldArchiveRecipe() async {
        let catalog = Catalog((0..<60).map { recipe($0, by: $0 < 30 ? Self.archive : cook($0)) })
        let (vm, repo) = tab(catalog)
        vm.start()
        while repo.isLoading { await repo.inFlight?.value }
        let before = vm.events.map(\.id)
        #expect(!before.contains(recipe(20, by: Self.archive).id))
        let opened = await repo.requestRecipe(author: Self.archive, dTag: "r20")
        #expect(opened?.pubkey == Self.archive)
        #expect(vm.events.map(\.id) == before)
    }

    /// The repository keeps the full list and pages from the oldest recipe it
    /// has fetched, held or not.
    @Test func repositoryListAndCursorAreUntouched() async {
        let catalog = Catalog((0..<400).map { recipe($0, by: $0 < 120 ? Self.archive : cook($0 % 37)) })
        let (vm, repo) = tab(catalog)
        vm.start()
        await idle(vm, repo)
        #expect(repo.recipes.map(\.createdAt) == repo.recipes.map(\.createdAt).sorted(by: >))
        #expect(catalog.untils.dropFirst().first == 1_000_000 - 49)
        #expect(vm.events.count + vm.heldCount == repo.recipes.count)
    }
}
