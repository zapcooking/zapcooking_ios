import Foundation
@testable import wisp

/// Fake relays, devices and signers around the real reader and `GroceryStore`. Keys are
/// generated, encryption and signatures are real, and nothing touches the network.
@MainActor
final class GroceryWorld {
    enum Step { case decrypt, encrypt, sign, publish, signDeletion }

    nonisolated static let one = "wss://one.example", two = "wss://two.example", three = "wss://three.example"
    nonisolated static let id = "party"

    let time = TestClock()
    var relays: [String: FakeRelay] = [:]
    /// The most a relay sends at once.
    var caps: [String: Int] = [:]
    var ignoresUntil = false
    /// What a relay sends with every answer, whatever it was asked for.
    var alsoSends: [String: [NostrEvent]] = [:]
    var writeRelays: [String]
    var signedIn: Set<String> = []
    var copies: [String: GroceryDeviceCopy] = [:]
    var now = 1_789_000_000
    var isRemote = false
    var signerRefuses = false
    /// Set when the signer has another account open, and signs as that one.
    var signsAs: Keypair?
    /// Runs just before each step, while the app waits for it.
    var before: (Step) async -> Void = { _ in }

    private var silentRelays: [String: PlannerSilentRelays] = [:]
    private var subscriptions: [String: [String]] = [:]
    private(set) var asked: Set<String> = []
    private(set) var requestCount = 0
    private(set) var published: [NostrEvent] = []
    private(set) var steps: [Step] = []

    var saves: [NostrEvent] { published.filter { $0.kind == GroceryEvents.kind } }
    var deletions: [NostrEvent] { published.filter { $0.kind == Nip09.kindDeletion } }
    func count(_ step: Step) -> Int { steps.filter { $0 == step }.count }

    /// The cook's own relays. The defaults answer with nothing unless added here.
    init(_ own: [FakeRelay]) {
        writeRelays = own.map(\.url)
        for url in RelayDefaults.defaults { relays[url] = FakeRelay(url, .answers) }
        for relay in own { relays[relay.url] = relay }
    }

    convenience init() { self.init([FakeRelay(Self.one, .answers), FakeRelay(Self.two, .answers)]) }

    var own: [FakeRelay] { writeRelays.compactMap { relays[$0] } }

    func account() throws -> Keypair {
        let priv = Schnorr.randomPrivkey()
        let keypair = Keypair(privkey: Hex.encode(priv), pubkey: Hex.encode(try Schnorr.xonlyPubkey(privkey32: priv)))
        signedIn.insert(keypair.pubkey)
        return keypair
    }

    func store(_ keypair: Keypair) -> GroceryStore { GroceryStore(keypair: keypair, env: environment) }

    func loaded(_ keypair: Keypair) async -> GroceryStore {
        let store = store(keypair)
        await time.finish { await store.load() }
        return store
    }

    // MARK: - What another device does

    /// A version of a list, saved the way another device would.
    @discardableResult
    func save(_ list: GroceryList, at date: Int, by keypair: Keypair, on urls: [String]? = nil) async throws -> NostrEvent {
        let event = try await GroceryEvents.make(list.setting(["updatedAt": .int(Int64(date))]), keypair: keypair)
        put(event, on: urls)
        return event
    }

    @discardableResult
    func saveRaw(_ plaintext: String, id: String = GroceryWorld.id, at date: Int, by keypair: Keypair) async throws -> NostrEvent {
        let content = try await GroceryCrypto.signer.encrypt(keypair, plaintext)
        let event = try await GroceryCrypto.signer.sign(keypair, GroceryEvents.kind, GroceryEvents.tags(for: id), content, date)
        put(event)
        return event
    }

    @discardableResult
    func delete(_ id: String = GroceryWorld.id, at date: Int, by keypair: Keypair, on urls: [String]? = nil) async throws -> NostrEvent {
        let event = try await GroceryEvents.makeDeletion(listId: id, eventId: nil, createdAt: date, keypair: keypair)
        put(event, on: urls)
        return event
    }

    func put(_ event: NostrEvent, on urls: [String]? = nil) {
        for url in urls ?? writeRelays { relays[url]?.records.append(event) }
    }

    /// Another app's record of the same kind.
    func other(_ number: Int, at date: Int, by keypair: Keypair) async throws -> NostrEvent {
        try await GroceryCrypto.signer.sign(keypair, GroceryEvents.kind, [["d", "other-\(number)"]], "x", date)
    }

    func others(_ count: Int, by keypair: Keypair, at date: (Int) -> Int) async throws -> [NostrEvent] {
        var records: [NostrEvent] = []
        for number in 1...count { records.append(try await other(number, at: date(number), by: keypair)) }
        return records
    }

    /// Copies of `event` with another date, and the id and signature of the real one.
    func changedCopies(of event: NostrEvent, _ count: Int, from date: Int) -> [NostrEvent] {
        (0..<count).map {
            NostrEvent(id: event.id, pubkey: event.pubkey, kind: event.kind, createdAt: date + $0, tags: event.tags,
                       content: event.content, sig: event.sig)
        }
    }

    func list(_ event: NostrEvent?, _ keypair: Keypair) async throws -> GroceryList? {
        guard let event, case .open(let list) = try await GroceryEvents.open(event, keypair: keypair) else { return nil }
        return list
    }

    // MARK: - What the app sees

    var environment: GroceryEnvironment {
        GroceryEnvironment(
            relays: { [self] _ in PlannerRelays(writeRelays: writeRelays) },
            reader: GroceryRelayReader(transport: transport, clock: time.clock),
            publish: { [self] event, urls in
                await step(.publish)
                asked.formUnion(urls)
                published.append(event)
                var accepted: [String] = []
                for relay in urls.compactMap({ relays[$0] }) {
                    relay.publishCount += 1
                    if case .down = relay.reading { continue }
                    if relay.saving != .rejects { relay.records.append(event) }
                    if relay.saving == .accepts { accepted.append(relay.url) }
                }
                return accepted
            },
            crypto: GroceryCrypto(
                encrypt: { [self] keypair, text in
                    await step(.encrypt)
                    if signerRefuses { throw MealPlanCrypto.SignerRefused() }
                    return try await GroceryCrypto.signer.encrypt(keypair, text)
                },
                decrypt: { [self] keypair, payload in
                    await step(.decrypt)
                    if signerRefuses { throw MealPlanCrypto.SignerRefused() }
                    return try await GroceryCrypto.signer.decrypt(keypair, payload)
                },
                sign: { [self] keypair, kind, tags, content, date in
                    await step(kind == Nip09.kindDeletion ? .signDeletion : .sign)
                    if signerRefuses { throw MealPlanCrypto.SignerRefused() }
                    return try await GroceryCrypto.signer.sign(signsAs ?? keypair, kind, tags, content, date)
                }
            ),
            deviceCopy: { [self] in copies[$0] ?? GroceryDeviceCopy() },
            keepDeviceCopy: { [self] in copies[$1] = $0 },
            silentRelays: { [self] pubkey in
                let known = silentRelays[pubkey] ?? PlannerSilentRelays()
                silentRelays[pubkey] = known
                return known
            },
            isSignedIn: { [self] in signedIn.contains($0) },
            isRemote: { [self] _ in isRemote },
            now: { [self] in now },
            clock: time.clock
        )
    }

    private func step(_ step: Step) async {
        steps.append(step)
        await before(step)
    }

    private func answer(_ relay: FakeRelay, _ filter: NostrFilter) -> [NostrEvent] {
        let cap = min(filter.limit ?? .max, caps[relay.url] ?? .max)
        func has(_ event: NostrEvent, _ name: String, _ values: [String]?) -> Bool {
            guard let values else { return true }
            return event.tags.contains { $0.count >= 2 && $0[0] == name && values.contains($0[1]) }
        }
        return Array(relay.records.filter {
            filter.kinds?.contains($0.kind) == true && filter.authors?.contains($0.pubkey) == true
                && (ignoresUntil || $0.createdAt <= filter.until ?? .max) && has($0, "d", filter.dTags) && has($0, "a", filter.aTags)
        }.sorted { ($0.createdAt, $1.id) > ($1.createdAt, $0.id) }.prefix(cap))
    }

    private var transport: RelayReadTransport {
        RelayReadTransport(
            subscribe: { [self] subId, urls, filters, sink in
                requestCount += 1
                asked.formUnion(urls)
                subscriptions[subId] = urls
                for relay in urls.compactMap({ relays[$0] }) {
                    relay.readCount += 1
                    let matching = filters.flatMap { answer(relay, $0) } + (alsoSends[relay.url] ?? [])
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

/// Short names used across the grocery tests.
@MainActor
enum Groceries {
    static func item(_ name: String, _ quantity: String = "", checked: Bool = false) -> GroceryItem {
        GroceryItem(id: name, name: name, quantity: quantity, checked: checked, addedAt: 1)
    }

    static func list(_ items: GroceryItem..., title: String = "Party", id: String = GroceryWorld.id) -> GroceryList {
        GroceryList(id: id, title: title, items: items, now: 1)
    }
}

extension GroceryList {
    /// As the cook reads it: "Milk", "Milk 2", "Milk 2 ✓".
    var rows: [String] {
        items.map { ([$0.name, $0.quantity, $0.checked ? "✓" : ""].filter { !$0.isEmpty }).joined(separator: " ") }
    }
}
