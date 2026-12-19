import Foundation
import Testing
@testable import wisp

/// Spec PR 4, tests N1 to N27. No network: pantry, the membership check and the
/// server are fakes, and the service tests use an in-process URLProtocol.

@MainActor
private final class ScoringWorld {
    static let score = NourishScore(
        overall: 7, overallLabel: "Strong",
        dimensions: [NourishDimension(name: "Real Food", score: 8)], improvements: ["Add greens"]
    )
    static let member = MembershipStatus(found: true, isActive: true, owner: true)
    static let nonMember = MembershipStatus(found: true, isActive: false, owner: true)

    let keypair = ScoringWorld.person(7), other = ScoringWorld.person(8)
    let consent: AiConsentStore
    var visible = true
    var active: String?
    var membership: MembershipStatus? = ScoringWorld.member
    var pantry: NourishFetchResult = .miss
    var reply: NourishScoreReply = .scored(ScoringWorld.score)
    /// Runs while the request is out.
    var duringSend: (() async -> Void)?
    var duringPantry: (() async -> Void)?
    private(set) var sent: [NourishScoreRequest] = []
    private(set) var signers: [String] = []
    private(set) var pantryReads = 0
    private(set) var membershipReads = 0
    private(set) var kept: [String: NourishScore] = [:]
    private(set) var scorer: NourishScorer!

    init(consented: Bool = true) throws {
        consent = AiConsentStore(defaults: try #require(UserDefaults(suiteName: "Nourish-\(UUID().uuidString)")), version: 2)
        active = keypair.pubkey
        if consented { consent.grant(pubkey: keypair.pubkey) }
        scorer = NourishScorer(env: NourishScorer.Environment(
            isVisible: { [unowned self] _ in visible },
            activePubkey: { [unowned self] in active },
            consent: consent,
            readMembership: { [unowned self] _ in
                membershipReads += 1
                guard let membership else { throw ZapCookingApiError.transport("offline") }
                return membership
            },
            readPantry: { [unowned self] _, _ in
                pantryReads += 1
                await duringPantry?()
                return pantry
            },
            send: { [unowned self] request, signer in
                sent.append(request)
                signers.append(signer.pubkeyHex)
                let reply = reply
                await duringSend?()
                return reply
            },
            keep: { [unowned self] in kept[NourishScorer.key(author: $1, dTag: $2)] = $0 }
        ))
    }

    static func person(_ seed: UInt8) -> Keypair {
        let key = Data(repeating: seed, count: 32)
        return Keypair(privkey: Hex.encode(key), pubkey: (try? Schnorr.xonlyPubkey(privkey32: key)).map(Hex.encode) ?? "")
    }

    static func key(_ event: NostrEvent) -> String {
        NourishScorer.key(author: event.pubkey, dTag: RecipeParser.dTag(event))
    }

    func step(_ event: NostrEvent, for person: Keypair? = nil) -> NourishStep? {
        scorer.step(Self.key(event), keypair: person ?? keypair)
    }

    func tap(_ event: NostrEvent, as person: Keypair? = nil) { scorer.score(event, keypair: person ?? keypair) }

    /// Waits for the recipe to reach a step that isn't in between.
    func settle(_ event: NostrEvent, for person: Keypair? = nil) async {
        await until { [NourishStep.checking, .scoring].contains(self.step(event, for: person)) == false }
    }

    func until(_ condition: () -> Bool) async {
        for _ in 0..<400 where !condition() { try? await Task.sleep(for: .milliseconds(5)) }
        #expect(condition(), "timed out")
    }
}

@MainActor
private func recipe(
    _ dTag: String = "stew", title: String? = "Stew", ingredients: [String] = ["1 kg beef", "½ cup wine"],
    servings: String? = "4", tags: [[String]] = [["t", "zapcooking"], ["t", "zapcooking-beef"]], content: String? = nil
) -> NostrEvent {
    NostrEvent(
        id: "id-\(dTag)", pubkey: String(repeating: "a", count: 64), kind: RecipeParser.recipeKind, createdAt: 1,
        tags: [["d", dTag]] + tags + (title.map { [["title", $0]] } ?? []),
        content: content ?? """
        ## Details
        - ⏲️ Prep time: 10 min
        \(servings.map { "- 🍽️ Servings: \($0)" } ?? "")
        \(ingredients.isEmpty ? "" : "## Ingredients\n" + ingredients.map { "- \($0)" }.joined(separator: "\n"))
        ## Directions
        1. Cook.
        """,
        sig: String(repeating: "0", count: 128)
    )
}

@MainActor
struct NourishOfferTests {
    private typealias W = ScoringWorld

    // MARK: Who sees it (N1 to N3)

    @Test func gate_needsTheFlagsTheUSStoreAndAKeyThatSigns() {
        #expect(!FeatureFlags.nourishScoringEnabled, "ships off")
        #expect(NourishScoringGate.visible(canSign: true, flagEnabled: true, isUSStorefront: true))
        #expect(!NourishScoringGate.visible(canSign: true, flagEnabled: false, isUSStorefront: true))
        #expect(!NourishScoringGate.visible(canSign: true, flagEnabled: true, nourishEnabled: false, isUSStorefront: true))
        #expect(!NourishScoringGate.visible(canSign: true, flagEnabled: true, isUSStorefront: false), "also when unknown")
        #expect(!NourishScoringGate.visible(canSign: false, flagEnabled: true, isUSStorefront: true))
    }

    @Test func hiddenMeansNothingInAnyState() {
        let steps: [NourishStep?] = [nil, .ready, .checking, .askingConsent, .scoring, .done(W.score), .membersOnly, .problem(.failed)]
        for step in steps {
            #expect(NourishStep.shown(step, pantryHasNoScore: true, hasIngredients: true, visible: false) == nil)
        }
    }

    @Test func hiddenSendsNothing() async throws {
        let world = try W()
        world.visible = false
        world.tap(recipe())
        #expect(world.step(recipe()) == nil)
        #expect(world.sent.isEmpty && world.membershipReads == 0)
    }

    // MARK: When to offer it (N4 to N8)

    private func pantry(_ outcome: RelayQueryOutcome) async -> NourishFetchResult {
        await NourishRepository(pantryQuery: { _ in outcome }, articlesQuery: { _ in [] }).fetchScore(author: "aa", dTag: "stew")
    }

    private func scoreEvent(_ content: String) -> NostrEvent {
        NostrEvent(id: "s", pubkey: NourishParser.servicePubkey, kind: 30078, createdAt: 1, tags: [], content: content, sig: "")
    }

    @Test func pantryRead_keepsNoAnswerApartFromNoScore() async {
        #expect(await pantry(.init(events: [], relaysResponded: 1, authChallenged: false)) == .miss)
        #expect(await pantry(.init(events: [], relaysResponded: 0, authChallenged: false)) == .noAnswer)
        #expect(await pantry(.init(events: [scoreEvent("{}")], relaysResponded: 1, authChallenged: false)) == .unreadable)
        #expect(await pantry(.init(events: [], relaysResponded: 1, authChallenged: true)) == .authRequired)
        guard case .scored(let score) = await pantry(.init(
            events: [scoreEvent(#"{"overall":{"score":6}}"#)], relaysResponded: 0, authChallenged: false
        )) else { Issue.record("a score that arrived counts"); return }
        #expect(score.overall == 6)
    }

    private func offered(_ result: NourishFetchResult, _ event: NostrEvent) async -> NourishStep? {
        let repository = RecipeRepository(relays: [])
        repository.ingest([event], reset: true)
        let model = RecipeDetailViewModel(repository: repository, loadProfile: { _ in nil }, nourish: StubNourish(result: result))
        await model.load(author: event.pubkey, dTag: RecipeParser.dTag(event))
        guard model.nourishUi == .hidden else { return nil }
        return NourishStep.shown(
            nil, pantryHasNoScore: model.pantryHasNoScore,
            hasIngredients: model.recipe?.content.ingredients.isEmpty == false, visible: true
        )
    }

    @Test func buttonOnlyWhenPantrySaysThereIsNoScore() async {
        #expect(await offered(.miss, recipe()) == .ready)
        for result in [NourishFetchResult.scored(W.score), .noAnswer, .unreadable, .authRequired] {
            #expect(await offered(result, recipe()) == nil)
        }
    }

    @Test func noButtonWithoutIngredients() throws {
        #expect(NourishStep.shown(nil, pantryHasNoScore: true, hasIngredients: false, visible: true) == nil)
        #expect(NourishScoreRequest(recipe(ingredients: [])) == nil)
    }

    @Test func reopeningTheRecipeForgetsTheOldAnswerUntilPantryAnswersAgain() async {
        let event = recipe()
        let repository = RecipeRepository(relays: [])
        repository.ingest([event], reset: true)
        let gate = PantryGate()
        let model = RecipeDetailViewModel(repository: repository, loadProfile: { _ in nil }, nourish: gate)
        await model.load(author: event.pubkey, dTag: "stew")
        #expect(model.pantryHasNoScore)
        gate.held = true
        let again = Task { await model.load(author: event.pubkey, dTag: "stew") }
        while gate.waiting == nil { await Task.yield() }
        #expect(!model.pantryHasNoScore)
        gate.waiting?.resume()
        await again.value
        #expect(model.pantryHasNoScore)
    }
}

/// Pantry that can be held back.
@MainActor
private final class PantryGate: NourishScoring {
    var held = false
    var waiting: CheckedContinuation<Void, Never>?

    func fetchScore(author: String, dTag: String) async -> NourishFetchResult {
        if held { await withCheckedContinuation { waiting = $0 } }
        return .miss
    }
}

@MainActor
struct NourishScorerTests {
    private typealias W = ScoringWorld

    // MARK: Consent and membership (N9 to N13)

    @Test func asksForConsentFirst_thenSendsOnce() async throws {
        let world = try W(consented: false)
        world.tap(recipe())
        #expect(world.step(recipe()) == .checking)
        await world.settle(recipe())
        #expect(world.step(recipe()) == .askingConsent)
        #expect(world.sent.isEmpty)
        world.scorer.allowConsent(W.key(recipe()))
        world.scorer.allowConsent(W.key(recipe()))
        #expect(world.consent.isGranted(pubkey: world.keypair.pubkey))
        await world.settle(recipe())
        #expect(world.step(recipe()) == .done(W.score))
        #expect(world.sent.count == 1)
    }

    @Test func notNow_sendsNothing_andTheButtonIsBack() async throws {
        let world = try W(consented: false)
        world.tap(recipe())
        await world.settle(recipe())
        world.scorer.declineConsent(W.key(recipe()))
        #expect(world.step(recipe()) == nil)
        #expect(!world.consent.hasStoredConsent(pubkey: world.keypair.pubkey))
        #expect(world.sent.isEmpty)
        world.tap(recipe())
        await world.settle(recipe())
        #expect(world.step(recipe()) == .askingConsent, "it can be asked again")
    }

    @Test func confirmedNonMember_isToldBeforeConsent() async throws {
        let world = try W(consented: false)
        world.membership = W.nonMember
        world.tap(recipe())
        await world.settle(recipe())
        #expect(world.step(recipe()) == .membersOnly)
        #expect(world.sent.isEmpty)
        // They may have joined since: opening the page again offers it again.
        world.scorer.opened(W.key(recipe()))
        #expect(world.step(recipe()) == nil)
    }

    @Test func a403_isOnlyNotAMember_whenTheCheckSaysSo() async throws {
        let cases: [(MembershipStatus?, NourishStep)] = [
            (W.nonMember, .membersOnly),
            (W.member, .problem(.unavailable)),
            (nil, .problem(.unavailable)),
            (MembershipStatus(found: true, isActive: false, owner: false), .problem(.unavailable)),
        ]
        for (status, expected) in cases {
            let world = try W()
            world.membership = status
            world.reply = .forbidden
            world.tap(recipe())
            await world.settle(recipe())
            #expect(world.step(recipe()) == expected)
            #expect(world.sent.count == 1)
            #expect(world.kept.isEmpty)
        }
    }

    // MARK: Results (N17, N18)

    @Test func success_showsAndKeepsTheScore_withoutReadingPantry() async throws {
        let world = try W()
        world.tap(recipe())
        await world.settle(recipe())
        #expect(world.step(recipe()) == .done(W.score))
        #expect(world.kept == [W.key(recipe()): W.score])
        #expect(world.pantryReads == 0 && world.membershipReads == 0)
        #expect(world.signers == [world.keypair.pubkey])
    }

    @Test func aKeptScore_isThereNextTime_withoutARequest() async {
        var reads = 0
        let repository = NourishRepository(
            pantryQuery: { _ in reads += 1; return .init(events: [], relaysResponded: 1, authChallenged: false) },
            articlesQuery: { _ in [] }
        )
        repository.keep(W.score, author: "aa", dTag: "a:b")
        #expect(await repository.fetchScore(author: "aa", dTag: "a:b") == .scored(W.score))
        #expect(reads == 0)
    }

    // MARK: Try again (N20, N21)

    @Test func tryAgain_findsTheScoreTheFirstRequestMade() async throws {
        let world = try W()
        world.reply = .problem(.failed)
        world.tap(recipe())
        await world.settle(recipe())
        #expect(world.step(recipe()) == .problem(.failed))
        world.pantry = .scored(W.score)
        world.tap(recipe())
        await world.settle(recipe())
        #expect(world.step(recipe()) == .done(W.score))
        #expect(world.sent.count == 1)
    }

    @Test func tryAgain_sendsNothingUnlessPantrySaysThereIsNoScore() async throws {
        for answer in [NourishFetchResult.noAnswer, .unreadable, .authRequired] {
            let world = try W()
            world.reply = .problem(.unsigned)
            world.tap(recipe())
            await world.settle(recipe())
            world.pantry = answer
            world.tap(recipe())
            await world.until { world.pantryReads == 1 }
            await world.settle(recipe())
            #expect(world.step(recipe()) == .problem(.unsigned), "the same error stays")
            #expect(world.sent.count == 1)
        }
    }

    @Test func tryAgain_sendsWhenThereIsStillNoScore() async throws {
        let world = try W()
        world.reply = .problem(.failed)
        world.tap(recipe())
        await world.settle(recipe())
        world.reply = .scored(W.score)
        world.tap(recipe())
        await world.settle(recipe())
        #expect(world.step(recipe()) == .done(W.score))
        #expect(world.pantryReads == 1 && world.sent.count == 2)
    }

    // MARK: Leaving the page (N22, N23)

    @Test func twoQuickTaps_sendOnce() async throws {
        let world = try W()
        world.tap(recipe())
        world.tap(recipe())
        await world.until { !world.sent.isEmpty }
        world.tap(recipe())
        await world.settle(recipe())
        world.tap(recipe())
        await world.settle(recipe())
        #expect(world.sent.count == 1)
    }

    @Test func anotherRecipe_neverShowsTheFirstOnesScore() async throws {
        let world = try W()
        let first = recipe("a"), second = recipe("b")
        var release: CheckedContinuation<Void, Never>?
        world.duringSend = { await withCheckedContinuation { release = $0 } }
        world.tap(first)
        await world.until { release != nil }
        world.scorer.closed(W.key(first))
        world.scorer.opened(W.key(second))
        #expect(world.step(second) == nil)
        #expect(world.step(first) == .scoring, "still going after its page closed")
        release?.resume()
        await world.settle(first)
        #expect(world.step(first) == .done(W.score))
        #expect(world.step(second) == nil)
        #expect(Array(world.kept.keys) == [W.key(first)])
    }

    @Test func closingThePageBeforeAnythingIsSent_stopsIt() async throws {
        let world = try W(consented: false)
        world.tap(recipe())
        await world.settle(recipe())
        world.scorer.closed(W.key(recipe()))
        #expect(world.step(recipe()) == nil)
        world.scorer.allowConsent(W.key(recipe()))
        #expect(!world.consent.hasStoredConsent(pubkey: world.keypair.pubkey))

        let retry = try W()
        retry.reply = .problem(.failed)
        retry.tap(recipe())
        await retry.settle(recipe())
        var release: CheckedContinuation<Void, Never>?
        retry.duringPantry = { await withCheckedContinuation { release = $0 } }
        retry.tap(recipe())
        await retry.until { release != nil }
        retry.scorer.closed(W.key(recipe()))
        #expect(retry.step(recipe()) == .problem(.failed))
        release?.resume()
        try await Task.sleep(for: .milliseconds(30))
        #expect(retry.step(recipe()) == .problem(.failed))
        #expect(retry.sent.count == 1)
    }

    // MARK: Accounts (N24)

    @Test func switchingDuringConsent_sendsAndStoresNothing() async throws {
        let world = try W(consented: false)
        world.tap(recipe())
        await world.settle(recipe())
        world.active = world.other.pubkey
        #expect(world.step(recipe(), for: world.other) == nil)
        world.scorer.allowConsent(W.key(recipe()))
        #expect(world.step(recipe()) == nil)
        #expect(world.sent.isEmpty)
        for person in [world.keypair, world.other] { #expect(!world.consent.hasStoredConsent(pubkey: person.pubkey)) }
    }

    @Test func switchingWhileScoring_showsAndKeepsNothing() async throws {
        let world = try W()
        world.duringSend = { world.active = world.other.pubkey }
        world.tap(recipe())
        await world.until { world.sent.count == 1 && world.step(recipe()) == nil }
        #expect(world.kept.isEmpty)
        #expect(world.step(recipe(), for: world.other) == nil)
    }

    @Test func theNextAccountStartsFresh() async throws {
        let world = try W()
        world.reply = .problem(.failed)
        world.tap(recipe())
        await world.settle(recipe())
        world.active = world.other.pubkey
        world.tap(recipe(), as: world.other)
        await world.settle(recipe(), for: world.other)
        #expect(world.step(recipe(), for: world.other) == .askingConsent, "consent isn't shared")
        #expect(world.pantryReads == 0, "not a Try again")
        #expect(world.step(recipe()) == nil)
    }

    @Test func aTapForAnAccountThatIsNotActive_doesNothing() async throws {
        let world = try W()
        world.tap(recipe(), as: world.other)
        #expect(world.step(recipe(), for: world.other) == nil)
        #expect(world.sent.isEmpty)
    }

    @Test func signer_refusesOnceTheAccountChanged() async throws {
        let person = W.person(7)
        var active = true
        let before = ActiveAccountSigner(delegate: LocalNip98Signer(keypair: person)) { active }
        #expect(try await before.signEvent(kind: 27235, content: "", tags: []).pubkey == person.pubkey)
        let during = ActiveAccountSigner(delegate: OnSignedNip98Signer(delegate: LocalNip98Signer(keypair: person)) {
            MainActor.assumeIsolated { active = false }
        }) { active }
        await #expect(throws: ActiveAccountSigner.AccountChanged.self) {
            try await during.signEvent(kind: 27235, content: "", tags: [])
        }
        await #expect(throws: ActiveAccountSigner.AccountChanged.self) {
            try await before.signEvent(kind: 27235, content: "", tags: [])
        }
    }

    // MARK: VoiceOver and wording (N27)

    @Test func announcesScoringDoneAndProblems() {
        #expect(NourishScoringText.announcement(.scoring) == "Scoring… (this can take a moment)")
        #expect(NourishScoringText.announcement(.done(W.score)) == "Nourish profile ready. 7 out of 10.")
        #expect(NourishScoringText.announcement(.membersOnly) == "Nourish scoring is a Cook+ members feature.")
        #expect(NourishScoringText.announcement(.problem(.failed)) == "We couldn't score this recipe. Check your connection and try again.")
        for quiet in [NourishStep.ready, .checking, .askingConsent] { #expect(NourishScoringText.announcement(quiet) == nil) }
    }
}

// MARK: - The request

/// Answers with the next scripted reply and records what was sent.
private nonisolated final class NourishStub: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var replies: [(status: Int, body: String)?] = []
    nonisolated(unsafe) private static var seen: [(url: String, authorization: String, body: Data)] = []

    /// Nil is a timeout.
    static func script(_ replies: [(status: Int, body: String)?]) { lock.withLock { self.replies = replies; seen = [] } }
    static var requests: [(url: String, authorization: String, body: Data)] { lock.withLock { seen } }

    static func service() -> NourishScoreService {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [NourishStub.self]
        return NourishScoreService(client: URLSession(configuration: configuration))
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        var body = request.httpBody ?? Data()
        if let stream = request.httpBodyStream {
            stream.open()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while case let count = stream.read(&buffer, maxLength: buffer.count), count > 0 { body.append(buffer, count: count) }
            stream.close()
        }
        let reply = Self.lock.withLock { () -> (status: Int, body: String)? in
            Self.seen.append((
                request.url?.absoluteString ?? "", request.value(forHTTPHeaderField: "Authorization") ?? "", body
            ))
            return Self.replies.isEmpty ? nil : Self.replies.removeFirst()
        }
        guard let reply, let url = request.url,
              let response = HTTPURLResponse(url: url, statusCode: reply.status, httpVersion: nil, headerFields: nil)
        else {
            client?.urlProtocol(self, didFailWithError: URLError(.timedOut))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(reply.body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

@MainActor
@Suite(.serialized)
struct NourishScoreServiceTests {
    private static let success = #"""
    {"success":true,"scores":{"overall":{"score":7,"label":"Strong"},"gut":{"score":2},"realFood":{"score":9}},
     "improvements":["Add greens"],"macros":{"perServing":{"kcal":420,"protein_g":30,"carbs_g":20,"fat_g":12},
     "servingsUsed":4,"servingsParsed":true,"confidence":"estimate","method":"llm-per100g-v1"}}
    """#

    // MARK: What's sent (N14 to N16)

    @Test func request_isTheRecipeAsPublished() throws {
        let event = recipe("tuscan:stew", tags: [["t", "zapcooking"], ["t", "zapcooking-beef"], ["t", "Beef"], ["t"]])
        let request = try #require(NourishScoreRequest(event))
        #expect(request.eventId == event.id)
        #expect(request.title == "Stew")
        #expect(request.ingredients == ["1 kg beef", "½ cup wine"])
        #expect(request.servings == "4")
        #expect(request.tags == ["zapcooking", "zapcooking-beef", "Beef"])
        #expect(request.recipePubkey == event.pubkey)
        #expect(request.recipeDTag == "tuscan:stew")
        let bare = try #require(NourishScoreRequest(recipe(title: nil, servings: nil)))
        #expect(bare.title == "stew" && bare.servings == "")
    }

    @Test func request_ignoresTheScale() async throws {
        let event = recipe()
        let repository = RecipeRepository(relays: [])
        repository.ingest([event], reset: true)
        let model = RecipeDetailViewModel(repository: repository, loadProfile: { _ in nil }, nourish: StubNourish())
        await model.load(author: event.pubkey, dTag: "stew")
        model.setScale(2)
        #expect(model.scaledIngredients.first == "2 kg beef")
        let world = try ScoringWorld()
        world.tap(try #require(model.event))
        await world.settle(event)
        #expect(world.sent.first?.ingredients == ["1 kg beef", "½ cup wine"])
        #expect(world.sent.first?.servings == "4")
    }

    /// The expected value is from the web's `computeContentHash` code, run in Node.
    @Test func contentHash_matchesTheWeb() throws {
        let content = "## Chef’s notes\n\nCrème brûlée 🍮 — e\u{0301} 👩‍🍳\n\n## Ingredients\n\n- 2 cups flour\n- 1 jalapeño\n\n## Directions\n\n1. Mix.\n\n \n\n"
        #expect(try #require(NourishScoreRequest(recipe(content: content))).contentHash
            == "2589bc7b0ece412adcb1e68998c3d90f114a923a75e2d4a7ce2ac7acf2360c2b")
    }

    @Test func theSignatureCoversTheExactBytes_andThereIsNoPubkeyField() async throws {
        Nip98HeaderCache.shared.clear()
        NourishStub.script([(200, Self.success)])
        let person = ScoringWorld.person(7)
        let request = try #require(NourishScoreRequest(recipe("signed")))
        let reply = await NourishStub.service().score(request, signer: LocalNip98Signer(keypair: person))
        guard case .scored(let score) = reply else { Issue.record("\(reply)"); return }
        #expect(score.overall == 7 && score.improvements == ["Add greens"])
        #expect(score.macros?.perServing.kcal == 420)

        let sent = try #require(NourishStub.requests.first)
        #expect(sent.url == "https://zap.cooking/api/nourish")
        let encoded = try #require(Data(base64Encoded: sent.authorization.replacingOccurrences(of: "Nostr ", with: "")))
        let event = try #require(NostrEvent.fromJSON(String(decoding: encoded, as: UTF8.self)))
        #expect(event.pubkey == person.pubkey && event.hasValidSignature())
        #expect(event.tags.contains(["payload", Nip98.sha256Hex(sent.body)]))
        #expect(event.tags.contains(["u", "https://zap.cooking/api/nourish"]))
        let json = try #require(try JSONSerialization.jsonObject(with: sent.body) as? [String: Any])
        #expect(Set(json.keys) == [
            "eventId", "title", "ingredients", "servings", "tags", "recipePubkey", "recipeDTag", "contentHash",
        ])
    }

    @Test func aTimeout_isNotSentAgain() async throws {
        Nip98HeaderCache.shared.clear()
        NourishStub.script([nil, (200, Self.success)])
        let request = try #require(NourishScoreRequest(recipe("timeout")))
        let reply = await NourishStub.service().score(request, signer: LocalNip98Signer(keypair: ScoringWorld.person(7)))
        #expect(reply == .problem(.failed))
        #expect(NourishStub.requests.count == 1)
    }

    @Test func nothingIsSentWhenSigningFailsOrTheAccountChanges() async throws {
        NourishStub.script([(200, Self.success)])
        let request = try #require(NourishScoreRequest(recipe("unsigned")))
        let watchOnly = Keypair(privkey: "", pubkey: String(repeating: "b", count: 64))
        #expect(await NourishStub.service().score(request, signer: LocalNip98Signer(keypair: watchOnly)) == .problem(.unsigned))
        #expect(await NourishStub.service().score(request, signer: RefusingSigner()) == .problem(.unsigned))
        let switched = ActiveAccountSigner(delegate: LocalNip98Signer(keypair: ScoringWorld.person(9))) { false }
        #expect(await NourishStub.service().score(request, signer: switched) == .accountChanged)
        #expect(NourishStub.requests.isEmpty)
    }

    // MARK: What comes back (N12, N19)

    @Test func map_statuses() {
        func map(_ status: Int, _ body: String = "") -> NourishScoreReply { NourishScoreService.map(status: status, body: Data(body.utf8)) }
        #expect(map(401) == .problem(.unsigned))
        #expect(map(403, #"{"success":false,"error":"Premium membership required for Nourish"}"#) == .forbidden)
        #expect(map(403, #"{"code":"NOT_MEMBER"}"#) == .forbidden)
        #expect(map(503) == .problem(.unavailable))
        #expect(map(500, #"{"success":false,"error":"Unable to verify membership at this time"}"#) == .problem(.unavailable))
        #expect(map(500, #"{"success":false,"error":"Membership service unavailable"}"#) == .problem(.unavailable))
        #expect(map(500, #"{"success":false,"error":"OpenAI API key not configured"}"#) == .problem(.failed))
        #expect(map(400) == .problem(.failed) && map(429) == .problem(.failed) && map(502, "<html>") == .problem(.failed))
    }

    @Test func map_neverMakesACardFromAnUnreadableAnswer() {
        for body in [
            #"{"success":true}"#, #"{"success":true,"scores":{}}"#, "not json",
            #"{"success":true,"scores":{"overall":{"score":7}}}"#,
            #"{"success":true,"scores":{"gut":{"score":7}}}"#,
            Self.success.replacingOccurrences(of: #""success":true"#, with: #""success":false"#),
            Self.success.replacingOccurrences(of: #""success":true,"#, with: ""),
        ] {
            #expect(NourishScoreService.map(status: 200, body: Data(body.utf8)) == .problem(.failed), "\(body)")
        }
    }

    @Test func usesTheLongTimeout() {
        #expect(NourishScoreService().client === HttpClientFactory.computeClient)
    }
}

/// A signer app that says no.
private nonisolated struct RefusingSigner: Nip98Signing {
    struct Refused: Error {}
    let pubkeyHex = String(repeating: "c", count: 64)
    func signEvent(kind: Int, content: String, tags: [[String]]) async throws -> NostrEvent { throw Refused() }
}

// MARK: - Consent wording (N25, N26)

struct AiConsentWordingTests {
    private let old = AiConsent.wording(nourishScoring: false, mealPlan: false)

    @Test func bothFlagsOff_nobodyIsAskedAgain() throws {
        #expect(old.version == 1)
        #expect(AiConsent.current == old, "both flags ship off")
        let defaults = try #require(UserDefaults(suiteName: "Wording-\(UUID().uuidString)"))
        defaults.set(1, forKey: AiConsent.key(pubkey: "pk"))
        #expect(AiConsentStore(defaults: defaults).isGranted(pubkey: "pk"))
    }

    @Test func eitherFlagOn_asksOnceWithTheNewText() throws {
        let nourish = AiConsent.wording(nourishScoring: true, mealPlan: false)
        #expect(nourish == AiConsent.wording(nourishScoring: false, mealPlan: true))
        #expect(nourish == AiConsent.wording(nourishScoring: true, mealPlan: true), "the second flag doesn't ask again")
        #expect(nourish.body.contains("a recipe you ask it to score") && nourish.body != old.body)
        #expect(nourish.body.contains("Nothing is sent unless you allow it."))
        #expect(nourish.settingsExplainer.contains("Nourish scoring"))
        let defaults = try #require(UserDefaults(suiteName: "Wording-\(UUID().uuidString)"))
        defaults.set(1, forKey: AiConsent.key(pubkey: "pk"))
        let store = AiConsentStore(defaults: defaults, version: nourish.version)
        #expect(!store.isGranted(pubkey: "pk"))
        store.grant(pubkey: "pk")
        #expect(store.isGranted(pubkey: "pk"))
    }
}
