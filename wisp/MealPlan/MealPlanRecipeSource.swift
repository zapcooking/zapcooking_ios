import Foundation

/// The recipes found for one request.
struct MealPlanRecipes {
    var candidates: [MealPlanCandidate] = []
    /// Places that couldn't be read: no relay answered, and the device had nothing. Also
    /// the saved recipes, when some weren't found and too few relays answered to be sure.
    var failed: Set<MealPlanGeneration.Source> = []
}

/// Finds recipes for Cheffy: the cook's own, saved ones and Explore. Port of Android
/// `repo/MealPlanCandidateSource.kt`.
///
/// It reads for itself and leaves the loading of other tabs alone. Unlike Android, it
/// says when a place couldn't be read, instead of acting as if it had no recipes.
struct MealPlanRecipeSource {

    static let mineLimit = 200
    static let exploreLimit = 150
    static let savedLimit = 64
    static let savedAtOnce = 8
    /// The longest one wait may take.
    static let wait: TimeInterval = 8
    /// The longest the whole load may take. Finding the relays and the saved lists takes
    /// one `wait` at most, so there is always time left for the recipes.
    static let wholeWait: TimeInterval = 16

    /// What's known about the account's saved lists.
    struct SavedLists {
        var lists: [RecipeBookmarkRepository.CookbookList]
        /// Enough relays answered, so nothing there means nothing.
        var isKnown: Bool
    }

    struct Environment {
        var reader = RelayReader()
        var clock = PlannerClock.live
        /// The cook's own read relays, added to the ones recipes are on.
        var readRelays: (_ pubkey: String) async -> [String] = { await RelayListRepository.shared.getReadRelays($0) }
        var deviceMine: (_ pubkey: String) async -> [NostrEvent] = {
            await EventStore.shared.loadRecentByAuthor(pubkey: $0, kinds: [RecipeParser.recipeKind], limit: mineLimit)
        }
        var deviceExplore: () async -> [NostrEvent] = { await EventStore.shared.seedRecipes(limit: exploreLimit) }
        var deviceRecipe: (_ pubkey: String, _ dTag: String) async -> [NostrEvent] = { pubkey, dTag in
            let stored = await EventStore.shared.loadAddressable(kind: RecipeParser.recipeKind, author: pubkey, dTag: dTag)
            return [RecipeRepository.shared.cached(author: pubkey, dTag: dTag), stored].compactMap { $0 }
        }
        var savedLists: (_ pubkey: String) -> SavedLists = { pubkey in
            let saved = RecipeBookmarkRepository.shared
            guard saved.owner == pubkey else { return SavedLists(lists: [], isKnown: false) }
            return SavedLists(lists: saved.lists, isKnown: saved.loadConfirmed)
        }
        /// For when the saved lists weren't loaded. Doesn't touch the Saved tab.
        var fetchLists: (_ pubkey: String) async -> RecipeBookmarkRepository.ListFetch = { pubkey in
            let saved = RecipeBookmarkRepository.Environment.production
            return await saved.fetchLists(saved.readRelays(pubkey), pubkey)
        }
        var isDeleted: (NostrEvent) -> Bool = {
            RecipeRepository.shared.isDeleted($0)
                || DeletionTracker.shared.isDeletedForEvent(eventId: $0.id, author: $0.pubkey)
        }
        /// Leaves out blocked people and reported recipes, as the Recipes tab does.
        var visible: ([NostrEvent]) -> [NostrEvent] = { RecipeRepository.shared.visible($0) }
    }

    var env = Environment()

    func load(_ source: MealPlanGeneration.Source, pubkey: String) async -> MealPlanRecipes {
        let deadline = env.clock.now() + Self.wholeWait
        // At the same time, so a slow relay costs one wait and not two.
        async let foundRelays = relays(pubkey)
        async let foundLists = source == .saved || source == .all ? savedLists(pubkey) : nil
        let (relays, lists) = await (foundRelays, foundLists)
        switch source {
        case .myRecipes: return await mine(pubkey, relays)
        case .saved: return await saved(pubkey, lists, relays, until: deadline)
        case .explore: return await explore(relays)
        case .all:
            async let mine = mine(pubkey, relays)
            async let saved = saved(pubkey, lists, relays, until: deadline)
            async let explore = explore(relays)
            let all = await [mine, saved, explore]
            return MealPlanRecipes(
                candidates: MealPlanCandidate.merge(all.map(\.candidates)),
                failed: all.reduce(into: []) { $0.formUnion($1.failed) }
            )
        }
    }

    /// Where recipes are kept, plus the cook's read relays. Leaves out relays that only
    /// index profiles: their "nothing" says nothing about recipes.
    private func relays(_ pubkey: String) async -> PlannerRelays {
        let own = await env.clock.within(Self.wait) { await env.readRelays(pubkey) } ?? []
        let indexOnly = Set(RelayDefaults.indexers).subtracting(RelayDefaults.articles).subtracting(RelayDefaults.defaults)
        return PlannerRelays(
            own: PlannerRelays.clean(RelayDefaults.articles + RelayDefaults.defaults + own).filter { !indexOnly.contains($0) },
            extra: []
        )
    }

    // MARK: - Places

    private func mine(_ pubkey: String, _ relays: PlannerRelays) async -> MealPlanRecipes {
        let device = await env.deviceMine(pubkey)
        let filter = RecipeFormats.primary.authorFeedFilter(author: pubkey, limit: Self.mineLimit, until: nil)
        return await window(.myRecipes, device, filter, relays, Self.mineLimit) { $0.pubkey == pubkey }
    }

    private func explore(_ relays: PlannerRelays) async -> MealPlanRecipes {
        let filter = RecipeFormats.primary.feedFilter(limit: Self.exploreLimit, until: nil)
        return await window(.explore, await env.deviceExplore(), filter, relays, Self.exploreLimit) { _ in true }
    }

    private func window(
        _ source: MealPlanGeneration.Source, _ device: [NostrEvent], _ filter: NostrFilter, _ relays: PlannerRelays,
        _ limit: Int, belongs: (NostrEvent) -> Bool
    ) async -> MealPlanRecipes {
        let read = await env.reader.read(
            [source], prefix: "cheffy", filters: [filter], relays: relays, limit: Self.wait,
            item: { _ in source }
        )[source]
        let events = usable((device + (read?.events ?? [])).filter(belongs))
            .sorted { PlannerLogic.isNewer($0, than: $1) }
        let candidates = await MealPlanCandidate.make(Array(events.prefix(limit)))
        let noAnswer = read?.finished.isEmpty != false
        return MealPlanRecipes(candidates: candidates, failed: candidates.isEmpty && noAnswer ? [source] : [])
    }

    /// Asks for a few recipes at a time, until `deadline`. Then it goes on with the ones
    /// that arrived.
    private func saved(
        _ pubkey: String, _ lists: [RecipeBookmarkRepository.CookbookList]?, _ relays: PlannerRelays, until deadline: TimeInterval
    ) async -> MealPlanRecipes {
        guard let lists else { return MealPlanRecipes(failed: [.saved]) }
        let addresses = RecipePickerLogic.savedAddresses(lists, by: pubkey).filter(MealPlanGeneration.isRecipeAddress)

        var found: [String: NostrEvent] = [:]
        for address in addresses {
            guard let parts = RecipeBookmarkRepository.parseCoordinate(address) else { continue }
            found[address] = usable(await env.deviceRecipe(parts.pubkey, parts.dTag)).first
        }
        let hadSome = !found.isEmpty

        var answered = false
        var someUnknown = false
        let missing = Array(addresses.filter { found[$0] == nil }.prefix(Self.savedLimit))
        // Not found, and not enough relays said it isn't there.
        var unknown = Set(missing)
        for start in stride(from: 0, to: missing.count, by: Self.savedAtOnce) {
            if Task.isCancelled { return MealPlanRecipes() }
            let left = deadline - env.clock.now()
            // Too short for a relay to answer.
            guard left >= RelayReader.Timing.poll * 2 else {
                someUnknown = true
                break
            }
            let asked = Array(missing[start..<min(start + Self.savedAtOnce, missing.count)])
            let filters = asked.compactMap { RecipeBookmarkRepository.parseCoordinate($0) }.map {
                RecipeFormats.primary.coordinateFilter(author: $0.pubkey, dTag: $0.dTag)
            }
            let reads = await env.reader.read(
                asked, prefix: "cheffy-saved", filters: filters, relays: relays, limit: min(Self.wait, left),
                item: { RecipeRepository.coordinate($0) }
            )
            for (address, read) in reads {
                found[address] = usable(read.events).first
                if read.complete || !read.events.isEmpty { unknown.remove(address) }
            }
            // A few silent relays are enough for this, also in a group that got its full time.
            if asked.contains(where: unknown.contains) { someUnknown = true }
            // Nobody there, so asking for the rest would only take longer.
            guard reads.values.contains(where: { !$0.finished.isEmpty || !$0.events.isEmpty }) else { break }
            answered = true
        }
        let candidates = await MealPlanCandidate.make(addresses.compactMap { found[$0] })
        let noAnswer = !missing.isEmpty && !answered && !hadSome
        return MealPlanRecipes(candidates: candidates, failed: noAnswer || someUnknown ? [.saved] : [])
    }

    /// The account's saved lists, or nil when they couldn't be loaded.
    private func savedLists(_ pubkey: String) async -> [RecipeBookmarkRepository.CookbookList]? {
        let held = env.savedLists(pubkey)
        if held.isKnown || !held.lists.isEmpty { return held.lists }
        guard let fetched = await env.clock.within(Self.wait, { await env.fetchLists(pubkey) }) else { return nil }
        var newest: [String: NostrEvent] = [:]
        for event in fetched.events
        where event.pubkey == pubkey && RecipeBookmarkRepository.isRecipeList(event) && event.hasValidSignature() {
            let dTag = RecipeParser.dTag(event)
            if PlannerLogic.isNewer(event, than: newest[dTag]) { newest[dTag] = event }
        }
        guard fetched.confirmed || !newest.isEmpty else { return nil }
        return newest.values.sorted { $0.id < $1.id }.map(RecipeBookmarkRepository.toModel)
    }

    /// The newest version of each recipe, without deleted, hidden and blocked ones. The
    /// newest is picked first, so an old copy can't stand in for a deleted recipe.
    private func usable(_ events: [NostrEvent]) -> [NostrEvent] {
        var newest: [String: NostrEvent] = [:]
        for event in events where event.kind == RecipeParser.recipeKind {
            let address = RecipeRepository.coordinate(event)
            if PlannerLogic.isNewer(event, than: newest[address]) { newest[address] = event }
        }
        return env.visible(Array(newest.values)).filter {
            RecipeFormats.forEvent($0) != nil && !HiddenRecipes.isHidden($0) && !env.isDeleted($0)
        }
    }
}

extension PlannerClock {
    /// What `work` gives, or nil when it takes longer than `seconds` or this task is
    /// cancelled. It doesn't wait for work that ignores being cancelled.
    func within<T: Sendable>(_ seconds: TimeInterval, _ work: @escaping @MainActor () async -> T) async -> T? {
        let (results, box) = AsyncStream.makeStream(of: T?.self)
        let running = Task { box.yield(await work()) }
        let timer = Task {
            try? await sleep(seconds)
            box.yield(nil)
        }
        defer {
            running.cancel()
            timer.cancel()
            box.finish()
        }
        for await result in results { return result }
        return nil
    }
}
