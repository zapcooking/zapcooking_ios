import Foundation
import Testing
@testable import wisp

/// A media server list that couldn't be read is never replaced. Against made-up relays.
@MainActor
final class MediaServerListTests {
    private let key = Schnorr.randomPrivkey()
    private let me: String
    private let relays = BlossomServerList.Relays(own: ["wss://mine.test"], top: ["wss://one.test", "wss://two.test", "wss://three.test"])
    private let suite = "media-servers-\(UUID().uuidString)"
    private let defaults: UserDefaults

    init() throws {
        me = Hex.encode(try Schnorr.xonlyPubkey(privkey32: key))
        defaults = try #require(UserDefaults(suiteName: suite))
    }
    deinit { UserDefaults.standard.removePersistentDomain(forName: suite) }

    private func list(_ servers: [String], at createdAt: Int, by other: Data? = nil) throws -> NostrEvent {
        try NostrEvent.sign(
            privkey32: other ?? key, pubkey: Hex.encode(try Schnorr.xonlyPubkey(privkey32: other ?? key)),
            kind: 10063, createdAt: createdAt, tags: servers.map { ["server", $0] }, content: ""
        )
    }

    /// `answers`: what each relay has. One that isn't in it doesn't answer.
    private func ask(_ answers: [String: [NostrEvent]]) -> BlossomServerList.Ask {
        { relays, _ in
            let found = relays.compactMap { answers[$0] }
            return (found.flatMap { $0 }, found.count)
        }
    }

    /// All relays have the same.
    private func refresh(_ events: [NostrEvent], answered: Bool = true) async -> [String] {
        let answers = Dictionary(uniqueKeysWithValues: answered ? relays.all.map { ($0, events) } : [])
        return await BlossomServerList.refresh(for: me, defaults: defaults, editing: { false }, find: { [relays] _ in relays }, ask: ask(answers))
    }

    private func read(_ answers: [String: [NostrEvent]], relays: BlossomServerList.Relays?) async -> BlossomServerList.Answer {
        await BlossomServerList.read(for: me, find: { _ in relays }, ask: ask(answers))
    }

    private var saved: [String]? { defaults.stringArray(forKey: "blossom_servers_\(me)") }
    private var cached: [String] { BlossomServerList.cached(for: me, defaults: defaults) }
    private func save(_ servers: [String], at createdAt: Int) {
        BlossomServerList.save(servers: servers, for: me, createdAt: createdAt, defaults: defaults)
    }

    // MARK: - Uploading

    @Test func withoutAnAnswerTheSavedListIsUsedAndKept() async {
        save(["https://mine.test"], at: 100)
        #expect(await refresh([], answered: false) == ["https://mine.test"])
        #expect(await refresh([]) == ["https://mine.test"])
        #expect(saved == ["https://mine.test"])
    }

    @Test func theDefaultIsUsedWhenNothingIsSaved_andNeverSaved() async throws {
        #expect(await refresh([], answered: false) == [BlossomServerList.defaultServer])
        #expect(await refresh([]) == [BlossomServerList.defaultServer])
        #expect(try await refresh([list([], at: 100)]) == [BlossomServerList.defaultServer])
        #expect(saved == nil)
    }

    @Test func theNewestListFromARelayIsSaved_butNotAnOlderOneThanTheSaved() async throws {
        // Saved by an older version of the app, so without a date.
        defaults.set([BlossomServerList.defaultServer], forKey: "blossom_servers_\(me)")
        let new = try list(["https://new.test", "https://second.test"], at: 200)
        let theirs = try list(["https://theirs.test"], at: 300, by: Schnorr.randomPrivkey())
        #expect(try await refresh([list(["https://old.test"], at: 100), new, theirs]) == ["https://new.test", "https://second.test"])
        #expect(saved == ["https://new.test", "https://second.test"])
        #expect(try await refresh([list(["https://old.test"], at: 100)]) == ["https://new.test", "https://second.test"])
        #expect(saved == ["https://new.test", "https://second.test"])
    }

    @Test func aListOnOnlyMyOwnRelayIsFound() async throws {
        let mine = try list(["https://mine.test"], at: 100)
        #expect(await read(["wss://mine.test": [mine], "wss://one.test": [], "wss://two.test": [], "wss://three.test": []], relays: relays)
                == .list(["https://mine.test"], createdAt: 100, canReplace: true))
    }

    @Test func thereIsNoListOnlyWhenEnoughRelaysSaySo_alsoMyOwn() async {
        #expect(await read([:], relays: relays) == .unread)
        #expect(await read(["wss://mine.test": []], relays: relays) == .unread)
        #expect(await read(["wss://one.test": [], "wss://two.test": [], "wss://three.test": []], relays: relays) == .unread)
        #expect(await read(["wss://mine.test": [], "wss://one.test": []], relays: relays) == .noList)
    }

    @Test func whenMyOwnRelaysCantBeLookedUp_nothingIsKnown() async {
        save(["https://mine.test"], at: 100)
        let answers = Dictionary(uniqueKeysWithValues: relays.all.map { ($0, [NostrEvent]()) })
        #expect(await read(answers, relays: nil) == .unread)
        #expect(await BlossomServerList.refresh(for: me, defaults: defaults, editing: { false }, find: { _ in nil }, ask: ask(answers)) == ["https://mine.test"])
    }

    @Test func aListThatIsntSignedRightIsntUsed_andDoesntMeanThereIsNone() async throws {
        let real = try list(["https://real.test"], at: 100)
        let odd = NostrEvent(id: real.id, pubkey: me, kind: 10063, createdAt: 200, tags: [["server", "https://odd.test"]], content: "", sig: real.sig)
        func all(_ events: [NostrEvent]) -> [String: [NostrEvent]] { Dictionary(uniqueKeysWithValues: relays.all.map { ($0, events) }) }
        #expect(await read(all([odd, real]), relays: relays) == .list(["https://real.test"], createdAt: 100, canReplace: true))
        #expect(await read(all([odd]), relays: relays) == .unread)
        #expect(await refresh([odd]) == [BlossomServerList.defaultServer])
        #expect(saved == nil)
    }

    @Test func anOldCopyWhileMyOwnRelaysAreSilent_isUsedForUploads_butCantBeEdited() async throws {
        let answers = try ["wss://one.test": [list(["https://old.test"], at: 100)], "wss://two.test": [], "wss://three.test": []]
        let answer = await read(answers, relays: relays)
        #expect(answer == .list(["https://old.test"], createdAt: 100, canReplace: false))
        let used = await BlossomServerList.refresh(for: me, defaults: defaults, editing: { false }, find: { [relays] _ in relays }, ask: ask(answers))
        #expect(used == ["https://old.test"])
        let screen = opened(answer)
        await screen.load()
        screen.removeServer(at: [0])
        #expect(screen.listState == .unread && screen.servers == ["https://old.test"])
        // One of two is enough, even if it doesn't have the list.
        let two = BlossomServerList.Relays(own: ["wss://mine.test", "wss://dead.test"], top: ["wss://one.test"])
        #expect(try await read(["wss://mine.test": [], "wss://one.test": [list(["https://old.test"], at: 100)]], relays: two)
                == .list(["https://old.test"], createdAt: 100, canReplace: true))
    }

    @Test func someoneWithoutWriteRelaysGetsTheUsualOnes() async throws {
        #expect(BlossomServerList.Relays(.failed, top: ["wss://one.test"]) == nil)
        let usual = try #require(BlossomServerList.Relays(.noList, top: ["wss://one.test", "wss://two.test"]))
        #expect(usual.own.isEmpty && usual.all == ["wss://one.test", "wss://two.test"])
        #expect(await read(["wss://one.test": []], relays: usual) == .noList)
        #expect(try await read(["wss://one.test": [list(["https://mine.test"], at: 100)]], relays: usual)
                == .list(["https://mine.test"], createdAt: 100, canReplace: true))
    }

    @Test func myOwnRelaysAndTheOthersAreAskedOnce() {
        #expect(BlossomServerList.Relays(own: ["wss://a.test"], top: ["wss://a.test", "wss://b.test"]).all == ["wss://a.test", "wss://b.test"])
        #expect(BlossomServerList.Relays(own: ["wss://a.test"], top: []).all == ["wss://a.test"])
        // Nothing is known about this person: the usual two.
        #expect(BlossomServerList.Relays(own: [], top: []).all.count == 2)
    }

    // MARK: - The Media Servers screen

    /// What the relays say, one after the other.
    private func opened(_ answers: BlossomServerList.Answer...) -> MediaServersViewModel {
        var left = answers
        return MediaServersViewModel(pubkey: me, defaults: defaults) { _ in left.isEmpty ? .unread : left.removeFirst() }
    }

    private func keypair() throws -> Keypair {
        let key = Data(repeating: 7, count: 32)
        return Keypair(privkey: Hex.encode(key), pubkey: Hex.encode(try Schnorr.xonlyPubkey(privkey32: key)))
    }

    @Test func afterAFailedRead_nothingCanBeChangedOrPublished_untilItIsRead() async throws {
        save(["https://mine.test", "https://second.test"], at: 100)
        let screen = opened(.unread, .list(["https://real.test"], createdAt: 200, canReplace: true))
        func tryToChange() {
            screen.newServerInput = "new.test"
            screen.addServer()
            screen.removeServer(at: [0])
            screen.moveServer(from: 0, to: 1)
        }
        tryToChange()
        #expect(screen.listState == .reading && screen.servers == ["https://mine.test", "https://second.test"])
        await screen.load()
        tryToChange()
        #expect(screen.listState == .unread && screen.servers == ["https://mine.test", "https://second.test"])
        // It ends before anything is signed or sent.
        await screen.publish(keypair: try keypair())
        #expect(screen.publishState == .failed("Your server list couldn't be read"))
        #expect(saved == ["https://mine.test", "https://second.test"])

        await screen.load()
        #expect(screen.listState == .read && screen.servers == ["https://real.test"])
        screen.addServer()
        #expect(saved == ["https://real.test", "https://new.test"])
    }

    @Test func changesThatArentPublishedYetStay() async {
        save(["https://changed.test"], at: 300)
        let screen = opened(.list(["https://real.test"], createdAt: 200, canReplace: true))
        await screen.load()
        #expect(screen.listState == .read && screen.servers == ["https://changed.test"])
    }

    @Test func aChangeStays_alsoWhenTheListItReplacesIsDatedAhead() async {
        let ahead = NostrClock.now() + 3600
        let first = opened(.list(["https://real.test"], createdAt: ahead, canReplace: true))
        await first.load()
        first.newServerInput = "new.test"
        first.addServer()
        let again = opened(.list(["https://real.test"], createdAt: ahead, canReplace: true))
        await again.load()
        #expect(again.servers == ["https://real.test", "https://new.test"])
    }

    @Test func someoneWithoutAListCanMakeOne() async {
        let screen = opened(.noList)
        await screen.load()
        #expect(screen.servers == [BlossomServerList.defaultServer] && saved == nil)
        screen.newServerInput = "mine.test"
        screen.addServer()
        screen.removeServer(at: [0])
        #expect(saved == ["https://mine.test"])
        // An empty list means the default again.
        screen.removeServer(at: [0])
        #expect(screen.servers.isEmpty && saved == nil && cached == [BlossomServerList.defaultServer])
    }
}
