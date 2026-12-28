import Foundation
import Testing
@testable import wisp

/// Fake relays around the real reader and view model. Keys are generated, signatures are
/// real, and nothing touches the network.
@MainActor
final class CommentWorld {
    static let first = "wss://relay.primal.net", second = "wss://nos.lol"

    struct Person {
        let key: Data
        let pubkey: String

        init() throws {
            key = Schnorr.randomPrivkey()
            pubkey = Hex.encode(try Schnorr.xonlyPubkey(privkey32: key))
        }

        func sign(_ kind: Int, _ tags: [[String]], _ content: String = "", at createdAt: Int = 1000) throws -> NostrEvent {
            try NostrEvent.sign(
                privkey32: key, pubkey: pubkey, kind: kind, createdAt: createdAt, tags: tags, content: content
            )
        }
    }

    let time = TestClock()
    let cook: Person, ann: Person, bob: Person
    var relays: [String: FakeRelay] = [:]
    var lists: ZapCookingBlockLists? = ZapCookingBlockLists(blockedPubkeys: [], blockedEventIds: [])
    var hidden: (NostrEvent) -> Bool = { _ in false }
    var deletedHere: Set<String> = []
    private(set) var requests: [NostrFilter] = []
    private var subscriptions: [String: [String]] = [:]
    private let suite = "recipe-comments-\(UUID().uuidString)"
    private(set) lazy var model = RecipeCommentsViewModel(env: environment)
    /// Closes the app and opens it again: only what's on the phone is left.
    func restart() {
        deletedHere = []
        model = RecipeCommentsViewModel(env: environment)
    }
    func remove(kind: Int) { relays.values.forEach { $0.records.removeAll { $0.kind == kind } } }

    init() throws {
        cook = try Person(); ann = try Person(); bob = try Person()
        for url in [Self.first, Self.second] { relays[url] = FakeRelay(url, .answers) }
    }

    deinit { UserDefaults().removePersistentDomain(forName: suite) }

    func put(_ events: NostrEvent..., on urls: [String]? = nil) {
        for url in urls ?? Array(relays.keys) { relays[url]?.records += events }
    }

    func set(_ reading: FakeRelay.Reading) { relays.values.forEach { $0.reading = reading } }

    func comment(
        _ by: Person, _ text: String, at: Int, answering parent: NostrEvent? = nil, recipe: String = "pasta"
    ) throws -> NostrEvent {
        let root = "30023:\(cook.pubkey):\(recipe)"
        return try by.sign(
            1111,
            [["A", root], ["K", "30023"], ["P", cook.pubkey]]
                + (parent.map { [["e", $0.id], ["k", "1111"], ["p", $0.pubkey]] }
                    ?? [["a", root], ["k", "30023"], ["p", cook.pubkey]]),
            text, at: at
        )
    }

    func open(_ recipe: String = "pasta") async {
        await time.finish { [self] in await model.load(author: cook.pubkey, dTag: recipe) }
        await settle()
    }

    /// Lets the delete requests come in.
    func settle() async { await time.run(30) }

    var texts: [String] { model.rows.map(\.event.content) }

    private var environment: RecipeCommentsEnvironment {
        RecipeCommentsEnvironment(
            reader: RelayReader(transport: transport, clock: time.clock),
            relays: { [self] _ in Array(relays.keys) + ["wss://pantry.zap.cooking"] },
            blockList: CommentBlockList(defaults: UserDefaults(suiteName: suite)!, now: { [self] in time.time }, fetch: { [self] in
                guard let lists else { throw URLError(.notConnectedToInternet) }
                return lists
            }),
            deleted: DeletedComments(defaults: UserDefaults(suiteName: suite)!),
            isDeleted: { [self] in deletedHere.contains($0.id) },
            isHidden: { [self] in hidden($0) },
            keep: { _ in },
            profiles: { _ in [:] }
        )
    }

    private static func matches(_ event: NostrEvent, _ filter: NostrFilter) -> Bool {
        func has(_ name: String, _ values: [String]?) -> Bool {
            values.map { values in event.tags.contains { $0.count > 1 && $0[0] == name && values.contains($0[1]) } } ?? true
        }
        return filter.kinds?.contains(event.kind) ?? true && filter.authors?.contains(event.pubkey) ?? true
            && has("A", filter.capitalATags) && has("e", filter.eTags)
    }

    /// Set to send events nobody asked for.
    var ignoresFilters = false

    private var transport: RelayReadTransport {
        RelayReadTransport(
            subscribe: { [self] subId, urls, filters, sink in
                requests += filters
                subscriptions[subId] = urls
                #expect(!urls.contains { $0.contains("pantry") })
                for relay in urls.compactMap({ relays[$0] }) {
                    relay.readCount += 1
                    let matching = relay.records.filter { event in
                        ignoresFilters || filters.contains { Self.matches(event, $0) }
                    }
                    @MainActor func send() { for event in matching { sink.onEvent(event, relay.url) } }
                    switch relay.reading {
                    case .answers, .answersTwice: send(); sink.onEose(relay.url)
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

@MainActor
struct RecipeCommentsViewModelTests {

    @Test func commentsFromSeveralRelays_showOnceEach_inOrder() async throws {
        let world = try CommentWorld()
        let first = try world.comment(world.ann, "first", at: 10)
        let reply = try world.comment(world.bob, "reply", at: 20, answering: first)
        world.put(reply, on: [CommentWorld.first])
        world.put(first)
        world.ignoresFilters = true
        world.put(try world.comment(world.ann, "other recipe", at: 5, recipe: "soup"))
        await world.open()
        #expect(world.model.status == .loaded)
        #expect(world.texts == ["first", "reply"])
        #expect(world.model.rows.map(\.depth) == [0, 1])
    }

    @Test func aForgedComment_isDropped() async throws {
        let world = try CommentWorld()
        let real = try world.comment(world.ann, "real", at: 10)
        world.put(NostrEvent(
            id: real.id, pubkey: world.bob.pubkey, kind: 1111, createdAt: 10, tags: real.tags, content: "forged", sig: real.sig
        ))
        await world.open()
        #expect(world.texts.isEmpty)
        #expect(world.model.status == .loaded)
    }

    @Test func noComments_isNotAFailure_evenWhenOneRelayIsDown() async throws {
        let world = try CommentWorld()
        world.relays[CommentWorld.second]?.reading = .down
        await world.open()
        #expect(world.model.status == .loaded)
        #expect(world.texts.isEmpty)
    }

    @Test func oneAnswerIsEnough_theScreenDoesNotWaitForASilentRelay() async throws {
        let world = try CommentWorld()
        world.relays[CommentWorld.second]?.reading = .silent
        let started = world.time.time
        let load = Task { await world.model.load(author: world.cook.pubkey, dTag: "pasta") }
        await world.time.run(until: { world.model.status == .loaded })
        #expect(world.time.time - started < 2)
        load.cancel()
        await world.settle()
    }

    /// A refusal, silence or no connection isn't "no comments".
    @Test func noAnswer_isAFailure_andTryAgainWorks() async throws {
        for reading in [FakeRelay.Reading.down, .refuses, .silent, .wantsLogin] {
            let world = try CommentWorld()
            world.put(try world.comment(world.ann, "first", at: 10))
            world.set(reading)
            await world.open()
            #expect(world.model.status == .failed)
            world.set(.answers)
            await world.time.finish { await world.model.retry() }
            #expect(world.model.status == .loaded)
            #expect(world.texts == ["first"])
        }
    }

    @Test func aFailedRefresh_leavesTheComments() async throws {
        let world = try CommentWorld()
        world.put(try world.comment(world.ann, "first", at: 10))
        await world.open()
        world.set(.down)
        await world.open()
        #expect(world.texts == ["first"])
        #expect(world.model.status == .loaded)
    }

    @Test func leavingWhileItLoads_isNotAFailure() async throws {
        let world = try CommentWorld()
        world.set(.silent)
        let load = Task { await world.model.load(author: world.cook.pubkey, dTag: "pasta") }
        await world.time.run(1)
        load.cancel()
        world.model.stop()
        await world.settle()
        #expect(world.model.status == .loading)
        world.set(.answers)
        await world.open()
        #expect(world.model.status == .loaded)
    }

    @Test func anotherRecipe_startsEmpty() async throws {
        let world = try CommentWorld()
        world.put(try world.comment(world.ann, "first", at: 10))
        await world.open()
        await world.open("soup")
        #expect(world.texts.isEmpty)
    }

    @Test func onlyItsOwnAuthor_canDeleteAComment() async throws {
        let world = try CommentWorld()
        let first = try world.comment(world.ann, "first", at: 10)
        let reply = try world.comment(world.bob, "reply", at: 20, answering: first)
        let under = try world.comment(world.ann, "under", at: 30, answering: reply)
        world.put(first, reply, under)
        world.put(try world.bob.sign(5, [["e", reply.id]]), try world.bob.sign(5, [["e", first.id]]))
        await world.open()
        #expect(world.texts == ["first", "under"])
        #expect(world.model.rows.map(\.depth) == [0, 1])
    }

    @Test func aDeletedComment_staysAwayAfterARestart_whenNoRelaySendsTheRequestAgain() async throws {
        let world = try CommentWorld()
        let first = try world.comment(world.ann, "first", at: 10)
        let mine = try world.comment(world.cook, "mine", at: 20)
        let stays = try world.comment(world.bob, "stays", at: 30)
        world.put(first, mine, stays)
        // One request also names a comment by someone else.
        world.put(try world.ann.sign(5, [["e", first.id], ["e", stays.id]]))
        await world.open()
        world.deletedHere = [mine.id]
        world.model.rebuild()
        #expect(world.texts == ["stays"])
        world.remove(kind: 5)
        world.restart()
        await world.open()
        #expect(world.texts == ["stays"])
    }

    @Test func onlyTheNewestDeletedComments_areKept() throws {
        let suite = "deleted-comments-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let deleted = DeletedComments(defaults: defaults, limit: 2)
        deleted.add(["a", "b"])
        deleted.add(["b", "c"])
        for list in [deleted, DeletedComments(defaults: defaults, limit: 2)] {
            #expect(["a", "b", "c"].filter(list.has) == ["b", "c"])
        }
    }

    @Test func manyComments_areAskedAboutInParts() async throws {
        let world = try CommentWorld()
        for i in 1...150 { world.put(try world.comment(world.ann, "\(i)", at: i), on: [CommentWorld.first]) }
        await world.open()
        await world.settle()
        let asked = world.requests.compactMap(\.eTags)
        #expect(asked.allSatisfy { $0.count <= 100 })
        #expect(Set(asked.flatMap { $0 }).count == 150)
        #expect(asked.flatMap { $0 }.count == 150)
    }

    @Test func mutingAndDeletingOnThisPhone_takeCommentsAwayAtOnce() async throws {
        let world = try CommentWorld()
        let first = try world.comment(world.ann, "first", at: 10)
        world.put(first, try world.comment(world.bob, "reply", at: 20, answering: first))
        await world.open()
        world.hidden = { $0.content == "reply" }
        world.model.rebuild()
        #expect(world.texts == ["first"])
        world.deletedHere = [first.id]
        world.model.rebuild()
        #expect(world.texts.isEmpty)
    }

    @Test func theSitesBlockList_applies_andStaysWhenTheSiteIsDown() async throws {
        let world = try CommentWorld()
        let first = try world.comment(world.ann, "first", at: 10)
        let reply = try world.comment(world.bob, "reply", at: 20, answering: first)
        world.put(first, reply, try world.comment(world.ann, "under", at: 30, answering: reply))
        world.lists = ZapCookingBlockLists(blockedPubkeys: [world.bob.pubkey.uppercased()], blockedEventIds: [])
        await world.open()
        #expect(world.texts == ["first"])
        world.lists = nil
        await world.time.run(120)
        await world.open()
        #expect(world.texts == ["first"])
    }

    @Test func aCommentSentFromThisPhone_showsAtOnce_andOnlyOnce() async throws {
        let world = try CommentWorld()
        await world.open()
        world.model.published(try world.comment(world.ann, "other recipe", at: 5, recipe: "soup"))
        let mine = try world.comment(world.ann, "mine", at: 10)
        world.model.published(mine)
        world.model.published(mine)
        await world.settle()
        #expect(world.texts == ["mine"])
        world.put(mine)
        await world.open()
        #expect(world.texts == ["mine"])
    }

    /// This screen would show it without a lock, and ask relays whether it was deleted.
    @Test func aPrivateComment_isNotShownHere() async throws {
        let world = try CommentWorld()
        await world.open()
        let answer = try world.comment(world.ann, "private", at: 10)
        PrivateInteractionStore.shared.rememberIsPrivate(answer.id)
        world.model.published(answer)
        await world.settle()
        #expect(world.texts.isEmpty)
    }
}
