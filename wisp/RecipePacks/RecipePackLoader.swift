import Foundation

/// What packs need from the rest of the app, replaceable in tests.
struct RecipePacksEnvironment {
    var reader: RelayReader
    /// The relays a person publishes to.
    var writeRelays: (_ pubkey: String) async -> RelayListRepository.WriteRelayLookup
    /// Packs kept on the device, from anyone.
    var storedPacks: () async -> [NostrEvent]
    /// The account's saved-packs list, if it's on the device.
    var storedList: (_ pubkey: String) async -> NostrEvent?
    /// Recipes kept on the device.
    var storedRecipes: () async -> [NostrEvent]
    /// Only packs and saved-packs lists. Keeping a pack's recipes would put them in
    /// the Recipes feed at the next start, and move where its next page begins.
    var keep: ([NostrEvent]) -> Void
    var visibility: PackVisibility
    var profiles: (_ pubkeys: [String]) async -> [String: ProfileData]

    static var live: RecipePacksEnvironment {
        RecipePacksEnvironment(
            reader: RelayReader(),
            writeRelays: { await RelayListRepository.shared.lookUpWriteRelays($0) },
            storedPacks: { await EventStore.shared.seedRecipePacks() },
            storedList: {
                await EventStore.shared.loadAddressable(
                    kind: RecipePackLoader.savedListKind, author: $0, dTag: RecipePackLoader.savedListDTag
                )
            },
            storedRecipes: { await EventStore.shared.seedRecipes() },
            keep: { events in
                guard !events.isEmpty else { return }
                Task { await EventPersistQueue.shared.enqueue(events) }
            },
            visibility: .live,
            profiles: { await ProfileRepository.shared.ensure($0) }
        )
    }
}

/// Asks relays for packs and their recipes. Holds nothing: the screens keep what it
/// returns.
struct RecipePackLoader {

    static let savedListKind = 30003
    static let savedListDTag = "zapcooking-saved-packs"
    static let discoverLimit = 60
    /// No relay should refuse a request for its size.
    static let filtersPerRequest = 10
    static let dTagsPerFilter = 50
    /// A pack's recipes are all settled within 15 seconds.
    static let recipeLimit: TimeInterval = 14.5

    static let relays = PlannerRelays(
        own: PlannerRelays.clean(RelayDefaults.defaults + RelayDefaults.articles), extra: []
    )
    /// Some packs and recipes are only here, so nothing is missing until it has
    /// finished. `isComplete` can pass without it.
    static let mainRelay = "wss://relay.nostr.net"

    let env: RecipePacksEnvironment

    /// The events of one list.
    struct ListRead {
        var events: [NostrEvent] = []
        var complete = false
        /// "None" can be believed.
        var provesNone = false
    }

    /// One thing that was looked up by its address.
    struct Lookup {
        var event: NostrEvent?
        /// When nothing was found, there really is nothing.
        var provesNone = false
    }

    // MARK: - Lists

    func discover() async -> ListRead {
        let filter = NostrFilter(
            kinds: [RecipeAddress.packKind], tTags: RecipePack.discoverTags, limit: Self.discoverLimit
        )
        let read = await env.reader.read(
            [0], prefix: "rp", filters: [filter], relays: Self.relays, needed: Self.mainRelay,
            item: { $0.kind == RecipeAddress.packKind ? 0 : nil },
            isAnswer: { _, events in RecipePack.newest(events).values.contains { RecipePack($0)?.isPublic == true } }
        )[0] ?? RelayItemRead()
        return ListRead(
            events: read.events, complete: read.complete,
            provesNone: read.complete && read.finished.contains(Self.mainRelay)
        )
    }

    func mine(_ pubkey: String) async -> ListRead {
        await own(NostrFilter(kinds: [RecipeAddress.packKind], authors: [pubkey], limit: Self.discoverLimit), pubkey) {
            $0.kind == RecipeAddress.packKind
        }
    }

    func savedList(_ pubkey: String) async -> ListRead {
        await own(
            NostrFilter(kinds: [Self.savedListKind], authors: [pubkey], dTags: [Self.savedListDTag]), pubkey
        ) { $0.kind == Self.savedListKind && RecipeAddress(of: $0).dTag == Self.savedListDTag }
    }

    /// Something the cook published: their write relays decide, and the pack relays
    /// can add to it.
    private func own(
        _ filter: NostrFilter, _ pubkey: String, _ matches: (NostrEvent) -> Bool
    ) async -> ListRead {
        let known: Bool, relays: PlannerRelays
        switch await env.writeRelays(pubkey) {
        case .found(let urls): (known, relays) = (true, Self.relays(adding: urls))
        case .noList: (known, relays) = (true, Self.relays(adding: []))
        // Show what the pack relays have, but don't call it everything.
        case .failed: (known, relays) = (false, Self.relays)
        }
        let read = await env.reader.read(
            [0], prefix: "rp", filters: [filter], relays: relays,
            item: { matches($0) && $0.pubkey == pubkey ? 0 : nil }
        )[0] ?? RelayItemRead()
        let complete = known && read.complete
        return ListRead(events: read.events, complete: complete, provesNone: complete)
    }

    private static func relays(adding writeRelays: [String]) -> PlannerRelays {
        let own = PlannerRelays(writeRelays: writeRelays).own
        return PlannerRelays(own: own, extra: relays.own.filter { !own.contains($0) })
    }

    // MARK: - By address

    /// Packs from the pack relays. One that isn't there may be on its author's.
    func packs(_ addresses: [RecipeAddress]) async -> [RecipeAddress: Lookup] {
        func isPack(_ event: NostrEvent?) -> Bool { event.flatMap(RecipePack.init) != nil }
        var result = await find(addresses, isAnswer: isPack)
        let missing = Dictionary(grouping: addresses.filter { !isPack(result[$0]?.event) }, by: \.author)
        let fromAuthors = await withTaskGroup(of: [RecipeAddress: Lookup].self) { group in
            for (author, theirs) in missing {
                group.addTask { @MainActor in await askAuthor(author, for: theirs) }
            }
            return await group.reduce(into: [:]) { $0.merge($1) { a, _ in a } }
        }
        for (address, theirs) in fromAuthors {
            let first = result[address] ?? Lookup()
            result[address] = Lookup(
                event: [first.event, theirs.event].compactMap { $0 }
                    .reduce(nil) { PlannerLogic.isNewer($1, than: $0) ? $1 : $0 },
                provesNone: first.provesNone && theirs.provesNone
            )
        }
        return result
    }

    private func askAuthor(_ author: String, for addresses: [RecipeAddress]) async -> [RecipeAddress: Lookup] {
        func all(_ provesNone: Bool) -> [RecipeAddress: Lookup] {
            Dictionary(uniqueKeysWithValues: addresses.map { ($0, Lookup(provesNone: provesNone)) })
        }
        switch await env.writeRelays(author) {
        case .failed: return all(false)
        // Nowhere else to ask.
        case .noList: return all(true)
        case .found(let urls):
            let own = PlannerRelays.clean(urls)
            guard !own.isEmpty else { return all(true) }
            return await find(addresses, on: PlannerRelays(own: own, extra: []), needed: nil)
        }
    }

    /// A pack's recipes, each reported as it arrives.
    func recipes(
        _ addresses: [RecipeAddress], onEvent: @escaping (RecipeAddress, NostrEvent) -> Void
    ) async -> [RecipeAddress: Lookup] {
        await find(
            addresses, limit: Self.recipeLimit,
            isAnswer: { $0.map(RecipeParser.isRecipe) == true }, onEvent: onEvent
        )
    }

    private func find(
        _ addresses: [RecipeAddress], on relays: PlannerRelays = RecipePackLoader.relays,
        needed: String? = RecipePackLoader.mainRelay, limit: TimeInterval = .infinity,
        isAnswer: @escaping (NostrEvent?) -> Bool = { $0 != nil },
        onEvent: @escaping (RecipeAddress, NostrEvent) -> Void = { _, _ in }
    ) async -> [RecipeAddress: Lookup] {
        let reader = env.reader
        return await withTaskGroup(of: [RecipeAddress: RelayItemRead].self) { group in
            for request in Self.requests(for: addresses) {
                group.addTask { @MainActor in
                    await reader.read(
                        request.addresses, prefix: "rp", filters: request.filters, relays: relays,
                        needed: needed, limit: limit,
                        item: { RecipeAddress(of: $0) },
                        isAnswer: { address, events in isAnswer(RecipePack.newest(events)[address]) },
                        onEvent: onEvent
                    )
                }
            }
            var result: [RecipeAddress: Lookup] = [:]
            for await reads in group {
                for (address, read) in reads {
                    result[address] = Lookup(
                        event: RecipePack.newest(read.events)[address],
                        provesNone: read.complete && (needed.map(read.finished.contains) ?? true)
                    )
                }
            }
            return result
        }
    }

    /// One filter per kind and author, so relays only return what was asked for, and
    /// never too many filters in one request.
    static func requests(for addresses: [RecipeAddress]) -> [(addresses: [RecipeAddress], filters: [NostrFilter])] {
        var order: [String] = []
        var groups: [String: [RecipeAddress]] = [:]
        for address in addresses {
            let key = "\(address.kind):\(address.author)"
            if groups[key] == nil { order.append(key) }
            groups[key, default: []].append(address)
        }
        let parts = order.flatMap { (groups[$0] ?? []).chunks(of: dTagsPerFilter) }
        return parts.chunks(of: filtersPerRequest).map { parts in
            (parts.flatMap { $0 }, parts.map { part in
                NostrFilter(kinds: [part[0].kind], authors: [part[0].author], dTags: part.map(\.dTag))
            })
        }
    }
}

private extension Array {
    func chunks(of size: Int) -> [[Element]] {
        stride(from: 0, to: count, by: size).map { Array(self[$0..<Swift.min($0 + size, count)]) }
    }
}
