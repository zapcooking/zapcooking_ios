import Foundation
import Testing
@testable import wisp

/// A post that is only in the Pantry stays there. Every account and post is made up, and nothing
/// reaches a real relay: what would be sent is caught by `RelayPool.publishProbe`.
@Suite(.serialized)
@MainActor
struct PantryPostTests {
    private let pantry = "wss://pantry.zap.cooking"
    private let elsewhere = "wss://nos.lol"

    // MARK: Where a post came from

    private func post(_ words: String = UUID().uuidString, kind: Int = 1, tags: [[String]] = []) -> NostrEvent {
        let author = String(repeating: "a", count: 64)
        return NostrEvent(
            id: NostrEvent.computeId(pubkey: author, createdAt: 1_700_000_000, kind: kind, tags: tags, content: words),
            pubkey: author, kind: kind, createdAt: 1_700_000_000, tags: tags, content: words, sig: String(repeating: "0", count: 128)
        )
    }

    private func changed(_ event: NostrEvent) -> NostrEvent {
        NostrEvent(id: event.id, pubkey: event.pubkey, kind: event.kind, createdAt: event.createdAt,
                   tags: event.tags, content: "other words", sig: event.sig)
    }

    private func repost(of event: NostrEvent) -> NostrEvent { post(event.toJSON(), kind: 6, tags: [["e", event.id]]) }

    @Test func onlyAPostFromThePantryAndNowhereElse_isHeld() {
        let posts = PantryPosts()
        let held = post(), pantryFirst = post(), publicFirst = post()
        #expect(!posts.holds("unknown"))

        posts.arrived(held, from: pantry)
        posts.arrived(held, from: "WSS://Pantry.Zap.Cooking/")
        #expect(posts.holds(held.id))

        posts.arrived(pantryFirst, from: pantry)
        #expect(posts.holds(pantryFirst.id))
        posts.arrived(pantryFirst, from: elsewhere)
        #expect(!posts.holds(pantryFirst.id))

        posts.arrived(publicFirst, from: elsewhere)
        posts.arrived(publicFirst, from: pantry)
        #expect(!posts.holds(publicFirst.id))
    }

    @Test(arguments: ["wss://pantry.zap.cooking.example.com", "wss://my-pantry.zap.cooking", "wss://example.com/pantry.zap.cooking"])
    func aRelayWithASimilarName_isNotThePantry(url: String) {
        let posts = PantryPosts(), event = post()
        posts.arrived(event, from: url)
        #expect(!posts.holds(event.id))
    }

    @Test func ourFeedRelay_doesNotMakeAPantryPostPublic() {
        let posts = PantryPosts(), event = post()
        posts.arrived(event, from: FeedRelay.url)
        #expect(!posts.holds(event.id), "no source is known")
        posts.arrived(event, from: pantry)
        posts.arrived(event, from: FeedRelay.url)
        #expect(posts.holds(event.id))
    }

    @Test func aPostInsideARepost_hasBeenWhereTheRepostWas() {
        let posts = PantryPosts(), event = post()
        posts.arrived(repost(of: event), from: pantry)
        #expect(posts.holds(event.id))
        // The same repost on a public relay carries the whole text there.
        posts.arrived(repost(of: event), from: elsewhere)
        #expect(!posts.holds(event.id))
    }

    @Test(arguments: [true, false], [true, false])
    func aChangedCopy_doesNotMakeAPantryPostPublic(insideARepost: Bool, changedFirst: Bool) {
        let posts = PantryPosts(), event = post()
        let copy = insideARepost ? repost(of: changed(event)) : changed(event)
        if changedFirst { posts.arrived(copy, from: elsewhere) }
        posts.arrived(event, from: pantry)
        if !changedFirst { posts.arrived(copy, from: elsewhere) }
        #expect(posts.holds(event.id))
        posts.arrived(event, from: elsewhere)
        #expect(!posts.holds(event.id), "the genuine one counts after it")
    }

    // MARK: Sending

    @MainActor
    private final class Phone {
        let me = Phone.account(), author = Phone.account()
        private let relay = "wss://\(UUID().uuidString.lowercased()).relay.test"
        private(set) var sent: [NostrEvent] = []

        init() {
            // So nothing is looked up on a real relay. Signed: a list without a valid signature isn't kept.
            for account in [me, author] {
                let list = try? NostrEvent.sign(privkey32: Hex.decode(account.privkey) ?? Data(), pubkey: account.pubkey, kind: 10002,
                                                createdAt: 1, tags: [["r", relay]], content: "")
                #expect(list.map { RelayListRepository.shared.ingest($0) } == true)
                UserDefaults.standard.set(["\(relay)\t\(account.pubkey)"], forKey: "relay_scoreboard_v1_\(account.pubkey)")
            }
            PublishProbes.add(relay) { [unowned self] event, relays in
                guard relays.contains(relay) else { return nil }
                sent.append(event)
                return relays
            }
        }

        func close() {
            PublishProbes.remove(relay)
            for account in [me, author] {
                for key in ["relaylist_", "relay_scoreboard_v1_"] { UserDefaults.standard.removeObject(forKey: key + account.pubkey) }
            }
        }

        static func account() -> Keypair {
            let key = Schnorr.randomPrivkey()
            return Keypair(privkey: Hex.encode(key), pubkey: (try? Schnorr.xonlyPubkey(privkey32: key)).map(Hex.encode) ?? "")
        }

        func post() throws -> NostrEvent {
            try NostrEvent.sign(privkey32: Hex.decode(author.privkey) ?? Data(), pubkey: author.pubkey, kind: 1,
                                createdAt: NostrClock.now() - 60, tags: [], content: "dinner \(UUID().uuidString)")
        }
    }

    private func withPhone(_ test: (Phone) async throws -> Void) async throws {
        try #require(ObjectBoxSetup.store != nil, "hosted store not set up")
        let phone = Phone()
        defer { phone.close() }
        try await test(phone)
    }

    @Test func aRepostOfAPantryPost_isRefused() async throws {
        try await withPhone { phone in
            let held = try phone.post(), both = try phone.post(), unknown = try phone.post()
            PantryPosts.shared.arrived(held, from: pantry)
            PantryPosts.shared.arrived(both, from: pantry)
            PantryPosts.shared.arrived(both, from: elsewhere)

            await #expect(throws: RepostSender.SendError.pantryPost) {
                try await RepostSender.shared.repost(held, keypair: phone.me)
            }
            #expect(phone.sent.isEmpty)

            try await RepostSender.shared.repost(both, keypair: phone.me)
            try await RepostSender.shared.repost(unknown, keypair: phone.me)
            #expect(phone.sent.map(\.kind) == [6, 6])
            #expect(!phone.sent.contains { $0.content.contains(held.id) })
        }
    }

    @Test func aBroadcastOfAPantryPost_isRefused() async throws {
        try await withPhone { phone in
            let held = try phone.post(), both = try phone.post(), unknown = try phone.post()
            PantryPosts.shared.arrived(held, from: pantry)
            PantryPosts.shared.arrived(both, from: pantry)
            PantryPosts.shared.arrived(both, from: elsewhere)

            await #expect(throws: PostBroadcaster.SendError.pantryPost) {
                try await PostBroadcaster.broadcast(held, from: phone.me.pubkey)
            }
            #expect(phone.sent.isEmpty)

            #expect(try await !PostBroadcaster.broadcast(both, from: phone.me.pubkey).isEmpty)
            #expect(try await !PostBroadcaster.broadcast(unknown, from: phone.me.pubkey).isEmpty)
            #expect(phone.sent.map(\.id) == [both.id, unknown.id])
        }
    }

    // MARK: The menus

    /// The menus are looked at in the simulator. Pinned here: what decides whether they offer it,
    /// and that the pool reports each copy with the post inside a repost.
    @Test func theMenus_askBeforeTheyOfferRepostOrBroadcast() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        func source(_ path: String) throws -> String {
            try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
        }
        let card = try source("PostCardView.swift")
        #expect(card.contains("} else if !PantryPosts.shared.holds(displayEventId) {"))
        #expect(card.contains("if !staysPrivate, !PantryPosts.shared.holds(target.id) {"))
        #expect(!card.contains("RelayPool.publish(event: target"))
        #expect(try source("wisp/ArticleView.swift").contains("if !PantryPosts.shared.holds(article.id) {"))
        #expect(try source("RelayPool.swift").contains("PantryPosts.shared.arrived(event, from: urlString)"))
    }
}
