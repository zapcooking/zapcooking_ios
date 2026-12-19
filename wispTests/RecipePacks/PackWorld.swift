import Foundation
@testable import wisp

/// Fake relays and a fake device around the real reader, loader and models. Keys are
/// generated, signatures are real, and nothing touches the network.
@MainActor
final class PackWorld {
    static let nostrNet = "wss://relay.nostr.net", nosLol = "wss://nos.lol", primal = "wss://relay.primal.net"
    static let pantry = "wss://pantry.zap.cooking"

    let time = TestClock()
    private(set) var relays: [String: FakeRelay] = [:]
    /// People without an entry have no relay list.
    var writeRelays: [String: RelayListRepository.WriteRelayLookup] = [:]
    var stored: [NostrEvent] = []
    var muted: Set<String> = []
    var reportedAuthors: Set<String> = []
    var reported: Set<String> = []

    private(set) var requests: [(relays: [String], filters: [NostrFilter])] = []
    private(set) var kept: [NostrEvent] = []

    init(_ reading: FakeRelay.Reading = .answers) {
        for url in RecipePackLoader.relays.own { relays[url] = FakeRelay(url, reading) }
    }

    func add(_ url: String, _ reading: FakeRelay.Reading = .answers) { relays[url] = FakeRelay(url, reading) }

    func set(_ reading: FakeRelay.Reading, on urls: [String]? = nil) {
        for url in urls ?? Array(relays.keys) { relays[url]?.reading = reading }
    }

    /// On every relay, unless told which.
    func put(_ event: NostrEvent, on urls: [String]? = nil) {
        for url in urls ?? Array(relays.keys) { relays[url]?.records.append(event) }
    }

    var filters: [NostrFilter] { requests.flatMap(\.filters) }
    func clearRequests() { requests = [] }

    // MARK: - People and events

    struct Person {
        let key: Data
        let pubkey: String

        func sign(_ kind: Int, _ tags: [[String]], at createdAt: Int = 1000, _ content: String = "") throws -> NostrEvent {
            try NostrEvent.sign(
                privkey32: key, pubkey: pubkey, kind: kind, createdAt: createdAt, tags: tags, content: content
            )
        }

        func pack(
            _ id: String, _ recipes: [String], at createdAt: Int = 1000, title: String? = nil,
            topics: [String] = ["recipe-pack", "zap-cooking"]
        ) throws -> NostrEvent {
            try sign(
                RecipeAddress.packKind,
                [["d", id]] + (title.map { [["title", $0]] } ?? []) + topics.map { ["t", $0] } + recipes.map { ["a", $0] },
                at: createdAt
            )
        }

        func recipe(_ id: String, at createdAt: Int = 1000) throws -> NostrEvent {
            try sign(
                RecipeParser.recipeKind, [["d", id], ["title", id], ["t", "zapcooking"]], at: createdAt,
                "## Ingredients\n\n- flour\n\n## Directions\n\n1. Mix."
            )
        }

        /// What deleting a recipe leaves behind.
        func blank(_ id: String, at createdAt: Int = 2000) throws -> NostrEvent {
            try sign(RecipeParser.recipeKind, [["d", id], ["deleted", "true"]], at: createdAt)
        }

        func savedPacks(_ packs: [String], at createdAt: Int = 1000) throws -> NostrEvent {
            try sign(
                RecipePackLoader.savedListKind,
                [["d", RecipePackLoader.savedListDTag]] + packs.map { ["a", $0] }, at: createdAt
            )
        }

        func address(_ id: String) -> String { "30023:\(pubkey):\(id)" }
        func packAddress(_ id: String) -> String { "30004:\(pubkey):\(id)" }
    }

    func person() throws -> Person {
        let key = Schnorr.randomPrivkey()
        return Person(key: key, pubkey: Hex.encode(try Schnorr.xonlyPubkey(privkey32: key)))
    }

    /// A pack with one recipe, on every relay.
    @discardableResult
    func publishPack(_ id: String, by person: Person, at createdAt: Int = 1000, on urls: [String]? = nil) throws -> NostrEvent {
        let pack = try person.pack(id, [person.address("soup")], at: createdAt)
        put(pack, on: urls)
        return pack
    }

    // MARK: - The app's side

    func model(_ person: Person) -> RecipePacksModel { RecipePacksModel(pubkey: person.pubkey, env: environment) }

    func detail(_ address: String, pack: NostrEvent? = nil, repository: RecipeRepository? = nil) -> RecipePackDetailModel {
        RecipePackDetailModel(
            address: RecipeAddress(address, kind: RecipeAddress.packKind)!, pack: pack.flatMap { RecipePack($0) },
            env: environment, repository: repository ?? RecipeRepository(relays: [])
        )
    }

    /// Opens a tab and waits for it.
    func load(_ model: RecipePacksModel, _ tab: RecipePacksTab) async {
        await time.finish { await model.refresh(tab) }
    }

    /// Opens a pack and waits for it and its recipes.
    func load(_ detail: RecipePackDetailModel) async {
        detail.open()
        await settle(detail)
    }

    func settle(_ detail: RecipePackDetailModel) async {
        await time.run(until: { detail.state != .loading && detail.count(.loading) == 0 })
        // A newer version may still be on its way.
        await time.run(60)
    }

    private var subscriptions: [String: [String]] = [:]

    var environment: RecipePacksEnvironment {
        RecipePacksEnvironment(
            reader: RelayReader(transport: transport, clock: time.clock),
            writeRelays: { [self] in writeRelays[$0] ?? .noList },
            storedPacks: { [self] in stored.filter { $0.kind == RecipeAddress.packKind } },
            storedList: { [self] pubkey in
                stored.first { $0.kind == RecipePackLoader.savedListKind && $0.pubkey == pubkey }
            },
            storedRecipes: { [self] in stored.filter { $0.kind == RecipeParser.recipeKind } },
            keep: { [self] in kept += $0 },
            visibility: PackVisibility(
                isMuted: { [self] in muted.contains($0) },
                isAuthorReported: { [self] in reportedAuthors.contains($0) },
                isReported: { [self] in reported.contains($0) }
            ),
            profiles: { _ in [:] }
        )
    }

    /// `#t` matches either tag, like a relay.
    private static func matches(_ event: NostrEvent, _ filter: NostrFilter) -> Bool {
        func has(_ name: String, _ values: [String]?) -> Bool {
            values.map { values in event.tags.contains { $0.count > 1 && $0[0] == name && values.contains($0[1]) } } ?? true
        }
        return filter.kinds?.contains(event.kind) ?? true && filter.authors?.contains(event.pubkey) ?? true
            && has("d", filter.dTags) && has("t", filter.tTags)
    }

    /// Set to send events nobody asked for.
    var ignoresFilters = false

    private var transport: RelayReadTransport {
        RelayReadTransport(
            subscribe: { [self] subId, urls, filters, sink in
                requests.append((urls, filters))
                subscriptions[subId] = urls
                for relay in urls.compactMap({ relays[$0] }) {
                    relay.readCount += 1
                    let matching = relay.records.filter { event in
                        ignoresFilters || filters.contains { Self.matches(event, $0) }
                    }
                    @MainActor func send() { for event in matching { sink.onEvent(event, relay.url) } }
                    switch relay.reading {
                    case .answers: send(); sink.onEose(relay.url)
                    case .answersTwice: send(); sink.onEose(relay.url); sink.onEose(relay.url)
                    case .stalls: send()
                    case .refuses: sink.onClosed(relay.url, "blocked: not allowed")
                    case .wantsLogin: sink.onAuth(relay.url)
                    case .silent, .down: break
                    case .answersAfter(let seconds):
                        Task {
                            try? await time.sleep(seconds)
                            send()
                            sink.onEose(relay.url)
                        }
                    }
                }
            },
            connected: { [self] subId in
                Set((subscriptions[subId] ?? []).filter { url in
                    if case .down? = relays[url]?.reading { return false }
                    return relays[url] != nil
                })
            },
            unsubscribe: { [self] in subscriptions[$0] = nil }
        )
    }
}

extension RecipePacksScreen {
    var titles: [String] {
        if case .packs(let packs, _) = self { return packs.map(\.title) }
        return []
    }

    var notices: [RecipePacksNotice] {
        switch self {
        case .packs(_, let notices), .onlyNotices(let notices): notices
        default: []
        }
    }
}
