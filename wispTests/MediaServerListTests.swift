import Foundation
import Testing
@testable import wisp

/// A media server list that couldn't be read is never replaced. Against made-up relays.
@MainActor
final class MediaServerListTests {
    private let me = String(repeating: "a", count: 64)
    private let relays = ["wss://one.test", "wss://two.test", "wss://three.test", "wss://four.test"]
    private let suite = "media-servers-\(UUID().uuidString)"
    private let defaults: UserDefaults

    init() throws { defaults = try #require(UserDefaults(suiteName: suite)) }
    deinit { UserDefaults.standard.removePersistentDomain(forName: suite) }

    private func list(_ servers: [String], at createdAt: Int, by author: String? = nil) -> NostrEvent {
        NostrEvent(id: "\(createdAt)", pubkey: author ?? me, kind: 10063, createdAt: createdAt, tags: servers.map { ["server", $0] }, content: "", sig: "")
    }

    private func refresh(_ events: [NostrEvent], answered: Int) async -> [String] {
        await BlossomServerList.refresh(for: me, relays: relays, defaults: defaults, editing: { false }) { _, _ in (events, answered) }
    }

    private var saved: [String]? { defaults.stringArray(forKey: "blossom_servers_\(me)") }
    private var cached: [String] { BlossomServerList.cached(for: me, defaults: defaults) }
    private func save(_ servers: [String], at createdAt: Int) {
        BlossomServerList.save(servers: servers, for: me, createdAt: createdAt, defaults: defaults)
    }

    // MARK: - Uploading

    @Test func withoutAnAnswerTheSavedListIsUsedAndKept() async {
        save(["https://mine.test"], at: 100)
        #expect(await refresh([], answered: 0) == ["https://mine.test"])
        #expect(await refresh([], answered: 4) == ["https://mine.test"])
        #expect(saved == ["https://mine.test"])
    }

    @Test func theDefaultIsUsedWhenNothingIsSaved_andNeverSaved() async {
        #expect(await refresh([], answered: 0) == [BlossomServerList.defaultServer])
        #expect(await refresh([], answered: 4) == [BlossomServerList.defaultServer])
        #expect(await refresh([list([], at: 100)], answered: 4) == [BlossomServerList.defaultServer])
        #expect(saved == nil)
    }

    @Test func theNewestListFromARelayIsSaved_butNotAnOlderOneThanTheSaved() async {
        // Saved by an older version of the app, so without a date.
        defaults.set([BlossomServerList.defaultServer], forKey: "blossom_servers_\(me)")
        let new = list(["https://new.test", "https://second.test"], at: 200)
        let theirs = list(["https://theirs.test"], at: 300, by: String(repeating: "b", count: 64))
        #expect(await refresh([list(["https://old.test"], at: 100), new, theirs], answered: 1) == ["https://new.test", "https://second.test"])
        #expect(saved == ["https://new.test", "https://second.test"])
        #expect(await refresh([list(["https://old.test"], at: 100)], answered: 4) == ["https://new.test", "https://second.test"])
        #expect(saved == ["https://new.test", "https://second.test"])
    }

    @Test func oneRelayOfManyWithoutAListSaysNothing() async {
        func read(_ answered: Int) async -> BlossomServerList.Answer {
            await BlossomServerList.read(for: me, relays: relays) { _, _ in ([], answered) }
        }
        #expect(await read(0) == .unread)
        #expect(await read(1) == .unread)
        #expect(await read(2) == .noList)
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
        let screen = opened(.unread, .list(["https://real.test"], createdAt: 200))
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
        let screen = opened(.list(["https://real.test"], createdAt: 200))
        await screen.load()
        #expect(screen.listState == .read && screen.servers == ["https://changed.test"])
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
