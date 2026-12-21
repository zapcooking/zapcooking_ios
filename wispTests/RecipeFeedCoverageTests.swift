import Foundation
import Testing
@testable import wisp

/// Filling the gap between the newest page and stored recipes: it carries on after
/// the app is closed, and it doesn't move what someone is reading.
@MainActor
struct RecipeFeedCoverageTests {

    /// One phone across launches: what it stored, and the saved coverage.
    @MainActor
    private final class Phone {
        var relays: [[NostrEvent]]
        /// Relays that don't answer, by position in `relays`.
        var silent: Set<Int> = []
        /// Relays that send their newest whatever page is asked for.
        var ignoresUntil: Set<Int> = []
        var stored: [String: NostrEvent] = [:]
        let defaults: UserDefaults
        private let suite = "recipe-coverage-\(UUID().uuidString)"
        var clock = 2_000_000

        /// Every page asked for.
        var untils: [Int?] = []
        /// After this many pages the relays stop answering, until `launch`.
        var hangAfter = Int.max
        /// Pages from this one on get no answer.
        var failFrom = Int.max
        private var answered = 0
        /// Nothing can be stored.
        var isFull = false
        /// Saving waits until this is false again.
        var savingHangs = false
        private(set) var isSaving = false

        init(_ relays: [[NostrEvent]]) {
            self.relays = relays
            defaults = UserDefaults(suiteName: suite)!
        }

        deinit { UserDefaults().removePersistentDomain(forName: suite) }

        func launch(
            hangAfter: Int = .max, fillTime: Duration = .seconds(20)
        ) -> (RecipeFeedViewModel, RecipeRepository) {
            self.hangAfter = hangAfter
            answered = 0
            let repo = RecipeRepository(
                relays: relays.indices.map { "wss://relay\($0).test" },
                isMuted: { _ in false }, isReported: { _ in false },
                seedCache: { Array(self.stored.values) },
                persist: { events in
                    self.isSaving = true
                    defer { self.isSaving = false }
                    repeat { await Task.yield() } while self.savingHangs
                    if self.isFull { throw CocoaError(.fileWriteOutOfSpace) }
                    for event in events { self.stored[event.id] = event }
                },
                fetchFeed: { await self.page($0) },
                fetchFeedAnswered: { self.relays.count - self.silent.count },
                coverageDefaults: defaults, fillTime: fillTime, now: { self.clock }
            )
            return (RecipeFeedViewModel(repository: repo), repo)
        }

        /// Every relay sends its own newest, and the app gets them all at once.
        private func page(_ filter: NostrFilter) async -> [NostrEvent]? {
            untils.append(filter.until)
            if untils.count >= failFrom { return nil }
            if answered >= hangAfter {
                try? await Task.sleep(for: .seconds(60))
                return nil
            }
            answered += 1
            await Task.yield()
            var found: [String: NostrEvent] = [:]
            for (index, relay) in relays.enumerated() where !silent.contains(index) {
                let until = ignoresUntil.contains(index) ? nil : filter.until
                let older = relay.filter { $0.createdAt <= until ?? .max }.sorted { $0.createdAt > $1.createdAt }
                for event in older.prefix(filter.limit ?? 50) { found[event.id] = event }
            }
            return Array(found.values)
        }

        /// Open the app and close it once the relays stop answering.
        func openAndClose(hangAfter: Int) async {
            let before = untils.count
            let (vm, repo) = launch(hangAfter: hangAfter)
            vm.start()
            while untils.count <= before + hangAfter, vm.settling != nil {
                if !repo.isLoading, !repo.isFilling, repo.hasLoaded { break }
                await Task.yield()
            }
            repo.inFlight?.cancel()
            repo.filling?.cancel()
        }
    }

    private static let archive = String(repeating: "e", count: 64)

    private func recipe(_ index: Int, at date: Int? = nil, by author: String? = nil, isRecipe: Bool = true) -> NostrEvent {
        NostrEvent(
            id: String(format: "%064x", index + 10_000),
            pubkey: author ?? String(format: "%064x", (index % 37 + 37) % 37 + 1),
            kind: RecipeParser.recipeKind,
            createdAt: date ?? 1_000_000 - index,
            tags: [["d", "r\(index)"], ["t", "zapcooking"], ["title", "Recipe \(index)"]],
            content: isRecipe ? "## Ingredients\n\n- flour\n\n## Directions\n\n1. Mix." : "An article.",
            sig: String(repeating: "0", count: 128)
        )
    }

    private func idle(_ vm: RecipeFeedViewModel, _ repo: RecipeRepository) async {
        while true {
            let task = vm.settling
            await task?.value
            if vm.settling == task, !repo.isLoading, !repo.isFilling { return }
        }
    }

    private func open(_ phone: Phone, fillTime: Duration = .seconds(20)) async -> (RecipeFeedViewModel, RecipeRepository) {
        let (vm, repo) = phone.launch(fillTime: fillTime)
        vm.start()
        await idle(vm, repo)
        return (vm, repo)
    }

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

    private func indexes(_ events: some Sequence<NostrEvent>) -> Set<Int> {
        Set(events.compactMap { Int($0.id, radix: 16) }.map { $0 - 10_000 })
    }

    /// A phone that has the whole catalog from `first` down, fetched properly.
    private func phone(with catalog: Range<Int>) async -> Phone {
        let phone = Phone([catalog.map { recipe($0) }])
        let (vm, repo) = await open(phone)
        await scrollThrough(vm, repo)
        #expect(indexes(phone.stored.values) == Set(catalog))
        phone.untils = []
        return phone
    }

    // MARK: - Carrying on

    @Test func fillGoesInRankingOrderBeforeAnyScrolling() async {
        let phone = await phone(with: 250..<400)
        phone.relays = [(0..<400).map { recipe($0) }]
        let (_, repo) = await open(phone)
        #expect(repo.recipes.map(\.id) == (0..<400).map { recipe($0).id })
        // The newest page, and two more to reach recipe 250. Nothing below it again.
        #expect(phone.untils.count == 3)
    }

    /// Closed after one page each time. Every launch gets further, and none starts again.
    @Test func closedPartway_carriesOnUntilEveryRecipeIsThere() async {
        let phone = await phone(with: 600..<700)
        phone.relays = [(0..<700).map { recipe($0) }]
        for launch in 1...7 {
            phone.untils = []
            await phone.openAndClose(hangAfter: 2)
            #expect(phone.untils.first == .some(nil))
            if launch < 6 { #expect(phone.untils.dropFirst().first == 1_000_000 - (launch * 99)) }
        }
        #expect(indexes(phone.stored.values) == Set(0..<700))
        let (_, repo) = await open(phone)
        #expect(repo.recipes.count == 700)
    }

    /// More recipes arrive between launches, so there are two gaps.
    @Test func secondInterruption_keepsTheFirstGap() async {
        let phone = await phone(with: 600..<700)
        phone.relays = [(300..<700).map { recipe($0) }]
        await phone.openAndClose(hangAfter: 1)
        phone.relays = [(0..<700).map { recipe($0) }]
        await phone.openAndClose(hangAfter: 1)
        #expect(indexes(phone.stored.values) == Set(0..<100).union(300..<400).union(600..<700))
        await phone.openAndClose(hangAfter: 3)
        let (_, repo) = await open(phone)
        #expect(indexes(repo.recipes) == Set(0..<700))
        // Recipes 300 to 399 were fetched before, so no page starts among them.
        let starts = phone.untils.compactMap { $0 }.map { 1_000_000 - $0 }
        #expect(!starts.contains { (301..<398).contains($0) })
    }

    @Test func moreThanEightPages_carriesOnNextTimeOrByScrolling() async {
        let phone = await phone(with: 1_500..<1_600)
        phone.relays = [(0..<1_600).map { recipe($0) }]
        let (vm, repo) = await open(phone)
        #expect(phone.untils.count == 1 + RecipeRepository.fillPageLimit)
        #expect(repo.recipes.count < 1_600)
        await scrollThrough(vm, repo)
        #expect(indexes(vm.events) == Set(0..<1_600))
    }

    @Test func outOfTime_stopsAndCarriesOnByScrolling() async {
        let phone = await phone(with: 250..<400)
        phone.relays = [(0..<400).map { recipe($0) }]
        let (vm, repo) = await open(phone, fillTime: .zero)
        #expect(phone.untils.count == 1)
        await scrollThrough(vm, repo)
        #expect(indexes(vm.events) == Set(0..<400))
    }

    /// Scrolling continues below what was already fetched, not through it again.
    @Test func loadMore_stepsOverWhatWasFetched() async {
        let phone = await phone(with: 250..<900)
        phone.relays = [(0..<1_000).map { recipe($0) }]
        let (vm, repo) = await open(phone)
        let asked = phone.untils.count
        await scrollThrough(vm, repo)
        #expect(indexes(vm.events) == Set(0..<1_000))
        #expect(phone.untils.count - asked <= 4)
    }

    @Test func noRelayAnswers_isNotCountedAsFetched() async {
        let phone = await phone(with: 250..<400)
        phone.relays = [(0..<400).map { recipe($0) }]
        phone.failFrom = 2
        let (_, offline) = await open(phone)
        #expect(offline.recipes.count == 250)
        phone.failFrom = .max
        let (_, repo) = await open(phone)
        #expect(repo.recipes.count == 400)
    }

    // MARK: - Stored recipes that go away

    @Test func storedRecipesWiped_startsAgain() async {
        let phone = await phone(with: 0..<400)
        phone.stored = [:]
        // Opened from a tag page since, so something old is stored.
        phone.stored["old"] = recipe(390)
        phone.defaults.removeObject(forKey: RecipeFeedCoverage.key)
        let (vm, repo) = await open(phone)
        await scrollThrough(vm, repo)
        #expect(indexes(vm.events) == Set(0..<400))
    }

    @Test func nothingStored_ignoresWhatWasSaved() async {
        let phone = await phone(with: 0..<400)
        phone.stored = [:]
        let (vm, repo) = await open(phone)
        await scrollThrough(vm, repo)
        #expect(indexes(vm.events) == Set(0..<400))
    }

    /// The store drops recipes older than 90 days but keeps the member's own.
    @Test func prunedRecipes_areFetchedAgain() async {
        let phone = await phone(with: 0..<400)
        phone.stored = phone.stored.filter { indexes([$0.value]).contains { $0 < 150 || $0 == 399 } }
        phone.defaults.set(1_000_000 - 149, forKey: RecipeFeedCoverage.prunedKey)
        let (vm, repo) = await open(phone)
        await scrollThrough(vm, repo)
        #expect(indexes(vm.events) == Set(0..<400))
    }

    @Test func afterAWeek_looksForRecipesARelayDidNotSend() async {
        let phone = await phone(with: 0..<400)
        phone.relays = [(0..<400).map { recipe($0) } + [recipe(1_000, at: 1_000_000 - 200)]]
        _ = await open(phone)
        #expect(phone.stored.count == 400)
        phone.clock += RecipeFeedCoverage.trustedFor + 1
        _ = await open(phone)
        #expect(phone.stored.count == 401)
    }

    /// The relay with most recipes was silent, and the other's few are spread over the whole catalog.
    @Test func shortNewestPageWithASilentRelay_isLookedAtAgainAfterAnHour() async {
        let phone = Phone([(0..<400).map { recipe($0) }, [3, 90, 180, 270, 399].map { recipe($0) }])
        phone.silent = [0]
        _ = await open(phone)
        #expect(phone.stored.count == 5)
        phone.silent = []
        // Not at every launch.
        _ = await open(phone)
        #expect(phone.stored.count < 400)
        phone.clock += RecipeFeedCoverage.doubtedFor + 1
        let (vm, repo) = await open(phone)
        await scrollThrough(vm, repo)
        #expect(indexes(phone.stored.values) == Set(0..<400))
    }

    /// The same, further down: it answered the newest page and then went quiet.
    @Test func shortOlderPageWithARelayGoneSilent_isLookedAtAgainAfterAnHour() async {
        let phone = Phone([(0..<400).map { recipe($0) }, [120, 399].map { recipe($0) }])
        let (vm, repo) = await open(phone)
        phone.silent = [0]
        await scrollThrough(vm, repo)
        #expect(phone.stored.count < 400)
        phone.silent = []
        phone.clock += RecipeFeedCoverage.doubtedFor + 1
        let (later, laterRepo) = await open(phone)
        await scrollThrough(later, laterRepo)
        #expect(indexes(phone.stored.values) == Set(0..<400))
    }

    /// Opened offline, so no page says how many relays usually answer.
    @Test func shortOlderPageAfterOpeningOffline_isLookedAtAgainAfterAnHour() async {
        let phone = Phone([(0..<400).map { recipe($0) }, [120, 399].map { recipe($0) }])
        phone.stored["old"] = recipe(50)
        phone.failFrom = 1
        phone.silent = [0, 1]
        let (vm, repo) = await open(phone)
        phone.failFrom = .max
        phone.silent = [0]
        await scrollThrough(vm, repo)
        #expect(indexes(phone.stored.values) == [50, 120, 399])
        phone.silent = []
        phone.clock += RecipeFeedCoverage.doubtedFor + 1
        let (later, laterRepo) = await open(phone)
        await scrollThrough(later, laterRepo)
        #expect(indexes(phone.stored.values) == Set(0..<400))
    }

    /// It sends its newest 100 for every page.
    @Test func relayThatIgnoresUntil_doesNotHoldPagingBack() async {
        let phone = Phone([(0..<500).map { recipe($0) }, (0..<100).map { recipe($0) }])
        phone.ignoresUntil = [1]
        let (vm, repo) = await open(phone)
        await scrollThrough(vm, repo)
        #expect(indexes(vm.events) == Set(0..<500))
        #expect(phone.untils.count < 12)
    }

    @Test func relayThatIsAlwaysSilent_doesNotBringTheCatalogBackEveryHour() async throws {
        let phone = Phone([(0..<250).map { recipe($0) }, []])
        phone.silent = [1]
        let (vm, repo) = await open(phone)
        await scrollThrough(vm, repo)
        #expect(phone.stored.count == 250)
        let saved = try #require(phone.defaults.data(forKey: RecipeFeedCoverage.key))
        #expect(try JSONDecoder().decode(RecipeFeedCoverage.self, from: saved).doubtedAt == nil)
    }

    @Test func forgetCoverage_stopsTheFill() async {
        let phone = await phone(with: 250..<400)
        phone.relays = [(0..<400).map { recipe($0) }]
        let (vm, repo) = phone.launch(hangAfter: 2)
        vm.start()
        while phone.untils.count < 3 { await Task.yield() }
        repo.forgetCoverage()
        #expect(!repo.isFilling)
        #expect(!repo.isLoading)
        #expect(repo.pageCursor == repo.oldestHeldCreatedAt)
    }

    /// Shown now, and fetched again next time.
    @Test func recipesThatCouldNotBeStored_areFetchedAgain() async {
        let phone = await phone(with: 250..<400)
        phone.relays = [(0..<400).map { recipe($0) }]
        phone.isFull = true
        let (_, full) = await open(phone)
        #expect(full.recipes.count == 400)
        #expect(phone.stored.count == 150)
        phone.isFull = false
        let (_, repo) = await open(phone)
        #expect(repo.recipes.count == 400)
        #expect(phone.stored.count == 400)
    }

    /// Logged out while a page is being saved. It must not bring its range back.
    @Test func logoutDuringASave_forgetsTheRange() async {
        let phone = Phone([(0..<400).map { recipe($0) }])
        phone.savingHangs = true
        let (vm, repo) = phone.launch()
        vm.start()
        while !phone.isSaving { await Task.yield() }
        let page = repo.inFlight
        repo.forgetCoverage()
        phone.savingHangs = false
        await page?.value
        #expect(!phone.isSaving)
        #expect(repo.pageCursor == repo.oldestHeldCreatedAt)
        #expect(phone.defaults.data(forKey: RecipeFeedCoverage.key) == nil)
    }

    // MARK: - What relays send

    /// The second relay's recipes are far apart, so its page reaches much further down.
    @Test func relaysStoppingAtDifferentDates_skipNothing() async {
        let dense = (0..<600).filter { $0 % 4 != 0 }.map { recipe($0) }
        let sparse = (0..<600).filter { $0 % 4 == 0 }.map { recipe($0) }
        let phone = Phone([dense, sparse])
        let (vm, repo) = await open(phone)
        await scrollThrough(vm, repo)
        #expect(indexes(vm.events) == Set(0..<600))
    }

    /// Articles under the recipe tag fill whole pages.
    @Test func pagesOfOtherArticles_areNotTheEnd() async {
        let phone = Phone([(0..<600).map { recipe($0, isRecipe: $0 < 80 || $0 >= 400) }])
        let (vm, repo) = await open(phone)
        await scrollThrough(vm, repo)
        #expect(indexes(vm.events) == Set(0..<80).union(400..<600))
    }

    @Test func recipesInTheSameSecond_skipNothing() async {
        let phone = Phone([(0..<500).map { recipe($0, at: 1_000_000 - $0 / 7) }])
        let (vm, repo) = await open(phone)
        await scrollThrough(vm, repo)
        #expect(indexes(vm.events) == Set(0..<500))
    }

    /// More in one second than a page holds can't all be fetched, but paging goes on.
    @Test func aWholePageInOneSecond_doesNotStopPaging() async {
        let phone = Phone([(0..<500).map { recipe($0, at: (50..<250).contains($0) ? 999_900 : 999_950 - $0) }])
        let (vm, repo) = await open(phone)
        await scrollThrough(vm, repo)
        #expect(Set(250..<500).isSubset(of: indexes(vm.events)))
    }

    /// Dated years ahead. It mustn't make everything since then look fetched.
    @Test func futureDatedRecipe_doesNotHideAGap() async {
        let phone = await phone(with: 300..<400)
        let future = recipe(5_000, at: 50_000_000)
        phone.relays = [(300..<400).map { recipe($0) } + [future]]
        _ = await open(phone)
        phone.relays = [(0..<400).map { recipe($0) } + [future]]
        let (_, repo) = await open(phone)
        #expect(indexes(repo.recipes) == Set(0..<400).union([5_000]))
    }

    // MARK: - Reading while it fills

    /// Every change to the list that the grid could see, from a fill of three pages.
    @Test func fillIsAddedInOneGo_andLoadMoreWaits() async {
        let phone = await phone(with: 350..<500)
        phone.relays = [(0..<600).map { recipe($0) }]
        let (vm, repo) = phone.launch()
        vm.start()
        while !repo.isFilling { await Task.yield() }
        let version = repo.recipesVersion
        #expect(!repo.isLoading)
        #expect(repo.recipes.count == 250)

        // To the end while it fills.
        let end = vm.events.suffix(4)
        end.forEach(vm.tileAppeared)
        repo.loadMore()
        #expect(!repo.isLoading)
        while repo.isFilling {
            #expect(repo.recipesVersion == version || repo.recipesVersion == version + 1)
            await Task.yield()
        }
        #expect(repo.recipesVersion == version + 1)
        await idle(vm, repo)
        #expect(repo.recipes.count >= 500)
    }

    /// Scrolled down: nothing up to the last card on screen moves, and what was
    /// found comes next, spread out.
    @Test func scrolledDown_cardsStayAndTheRestGoesBelow() async {
        let phone = await phone(with: 250..<400)
        phone.relays = [(0..<400).map { recipe($0, by: $0 < 250 && $0 % 5 != 0 ? Self.archive : nil) }]
        let (vm, repo) = phone.launch()
        vm.start()
        while !repo.isFilling { await Task.yield() }
        let before = vm.events
        before[30..<36].forEach(vm.tileAppeared)
        await idle(vm, repo)
        #expect(vm.events.prefix(36).map(\.id) == before.prefix(36).map(\.id))
        #expect(indexes(vm.events[36..<80]).contains { (100..<250).contains($0) })
        for start in stride(from: 0, to: vm.events.count - 20, by: 20) {
            #expect(vm.events[start..<start + 20].filter { $0.pubkey == Self.archive }.count <= 4)
        }
        #expect(vm.events.count + vm.heldCount == 400)
    }

    /// A recipe is open over the grid, so every card has left the screen.
    @Test func recipeOpenOverTheGrid_stillKeepsThePlace() async {
        let phone = await phone(with: 250..<400)
        phone.relays = [(0..<400).map { recipe($0, by: $0 < 100 ? Self.archive : nil) }]
        let (vm, repo) = phone.launch()
        vm.start()
        while !repo.isFilling { await Task.yield() }
        let before = vm.events
        before[30..<36].forEach(vm.tileAppeared)
        before[30..<36].forEach(vm.tileDisappeared)
        await idle(vm, repo)
        #expect(vm.events.prefix(36).map(\.id) == before.prefix(36).map(\.id))
    }

    /// The newest page is all one author's, so stored recipes are in the first rows
    /// until the gap is filled.
    @Test func atTheTop_theFillGoesInRankingOrder() async {
        let phone = await phone(with: 250..<400)
        phone.relays = [(0..<400).map { recipe($0, by: $0 < 100 ? Self.archive : nil) }]
        let (vm, repo) = phone.launch()
        vm.start()
        while !repo.isFilling { await Task.yield() }
        #expect(vm.events[4].id == recipe(250).id)
        vm.events.prefix(6).forEach(vm.tileAppeared)
        await idle(vm, repo)
        #expect(vm.events[4].id == recipe(100).id)
        #expect(vm.events.map(\.id) == RecipeFeedSpread.arrange(repo.recipes, author: \.pubkey).cards.map(\.id))
    }

    /// The spinner stops when the newest page is in. A refresh during a fill keeps
    /// what the fill had found.
    @Test func refreshDuringAFill_keepsWhatItFound() async {
        let phone = await phone(with: 350..<400)
        phone.relays = [(0..<400).map { recipe($0) }]
        let (vm, repo) = phone.launch(hangAfter: 2)
        vm.start()
        while phone.untils.count < 3 { await Task.yield() }
        phone.hangAfter = .max
        phone.failFrom = phone.untils.count + 2
        await vm.refresh()
        await idle(vm, repo)
        #expect(indexes(repo.recipes).isSuperset(of: 0..<198))
    }

    // MARK: - The saved stretches

    @Test func spans_joinWhenTheyMeet() {
        var coverage = RecipeFeedCoverage()
        coverage.add(top: 100, bottom: 80)
        coverage.add(top: 200, bottom: 150)
        #expect(coverage.spans == [.init(top: 200, bottom: 150), .init(top: 100, bottom: 80)])
        #expect(coverage.reached == 150)
        #expect(!coverage.isComplete(downTo: 80))
        #expect(!coverage.isComplete(downTo: nil))
        coverage.add(top: 150, bottom: 101)
        #expect(coverage.spans.count == 2)
        coverage.add(top: 101, bottom: 90)
        #expect(coverage.spans == [.init(top: 200, bottom: 80)])
        #expect(coverage.isComplete(downTo: 80))
        #expect(coverage.isComplete(downTo: nil))
        #expect(!coverage.isComplete(downTo: 79))
        coverage.forget(olderThan: 120)
        #expect(coverage.spans == [.init(top: 200, bottom: 120)])
        coverage.forget(olderThan: 300)
        #expect(coverage.reached == nil)
    }

    @Test func reach_isTheLastDateEveryRelayGotTo() {
        let events = (0..<150).map { recipe($0) }
        #expect(RecipeRepository.reach(of: events, until: nil, limit: 100) == 1_000_000 - 99)
        #expect(RecipeRepository.reach(of: events + events, until: nil, limit: 100) == 1_000_000 - 99)
        #expect(RecipeRepository.reach(of: Array(events.prefix(60)), until: nil, limit: 100) == 1_000_000 - 59)
        #expect(RecipeRepository.reach(of: [], until: nil, limit: 100) == nil)
        #expect(RecipeRepository.reach(of: [events[0]], until: 1_000_000, limit: 100) == nil)
    }
}
