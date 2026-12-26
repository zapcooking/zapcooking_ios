import Foundation
import Testing
@testable import wisp

/// A post its author deletes leaves every open list once a relay has taken the request, and
/// stays when none did. Nobody else's request removes it.
///
/// Serialized: `DeletionTracker.shared` and the notifications are shared by the whole process.
@Suite(.serialized)
@MainActor
struct DeletedPostsLeaveListsTests {
    private let me: Keypair
    private let key: Data
    private let stranger = String(repeating: "c", count: 64)

    init() throws {
        key = Schnorr.randomPrivkey()
        me = Keypair(privkey: Hex.encode(key), pubkey: Hex.encode(try Schnorr.xonlyPubkey(privkey32: key)))
    }

    private func signed(_ content: String, kind: Int = 1) throws -> NostrEvent {
        try NostrEvent.sign(
            privkey32: key, pubkey: me.pubkey, kind: kind, createdAt: 1_000, tags: [["t", "foodstr"]], content: content
        )
    }

    private func repost(of inner: NostrEvent) throws -> NostrEvent {
        let json = try JSONSerialization.data(withJSONObject: [
            "id": inner.id, "pubkey": inner.pubkey, "kind": inner.kind, "created_at": inner.createdAt,
            "tags": inner.tags, "content": inner.content, "sig": inner.sig,
        ])
        return NostrEvent(
            id: String(repeating: "d", count: 64), pubkey: stranger, kind: 6, createdAt: 1_100,
            tags: [["e", inner.id], ["p", inner.pubkey], ["t", "foodstr"]],
            content: String(decoding: json, as: UTF8.self), sig: ""
        )
    }

    /// Signs for real. `taken`: whether a relay takes the request.
    private func sender(taken: Bool) -> DeletionSender {
        let (key, pubkey) = (key, me.pubkey)
        return DeletionSender(
            writeRelays: { _ in ["wss://one.test"] },
            ask: { _, _ in [] },
            sign: { _, tags, reason, date in
                try NostrEvent.sign(privkey32: key, pubkey: pubkey, kind: 5, createdAt: date, tags: tags, content: reason)
            },
            send: { _, _ in taken }
        )
    }

    /// Every list in the app that has to drop it, each holding `events`.
    @MainActor private final class Lists {
        let home: FeedViewModel
        let profile: ProfileViewModel
        let search: SearchViewModel
        let hashtag: HashtagFeedViewModel
        let trending: TrendingFeedViewModel
        let global: OnlyFoodFeedViewModel

        init(_ me: Keypair, holding events: [NostrEvent]) async {
            home = FeedViewModel(keypair: me)
            profile = ProfileViewModel(pubkey: me.pubkey, activeUserPubkey: me.pubkey)
            search = SearchViewModel(keypair: me)
            hashtag = HashtagFeedViewModel(keypair: me, source: .single("foodstr"))
            trending = TrendingFeedViewModel(keypair: me)
            global = OnlyFoodFeedViewModel(
                pubkey: me.pubkey,
                filter: OnlyFoodFilter(
                    nowSeconds: { 2_000 }, isUserBlocked: { _ in false }, containsMutedWord: { _ in false },
                    isThreadMuted: { _ in false }, isDeleted: { _ in false }, isWotFiltered: { _ in false }
                ),
                query: { _ in OnlyFoodQueryResult(events: events, connected: true, anySent: true, eoseFired: true) },
                seedCache: { [] },
                persist: { _ in }
            )
            home.events = events
            profile.rootNotes = events
            profile.replies = events
            profile.sortedNotes = events
            profile.sortedReplies = events
            profile.galleryPosts = events
            profile.comments = events
            profile.conversationNotes = events
            // Seeded before `start()`, so that neither of them loads.
            hashtag.events = events
            trending.events = events
            await hashtag.start()
            await trending.start()
            search.start()
            search.notes = events
            await global.startAndWait()
        }

        var all: [String: [NostrEvent]] {
            [
                "home": home.events, "notes": profile.rootNotes, "replies": profile.replies,
                "sorted notes": profile.sortedNotes, "sorted replies": profile.sortedReplies,
                "gallery": profile.galleryPosts, "comments": profile.comments, "conversation": profile.conversationNotes,
                "search": search.notes, "hashtag": hashtag.events, "trending": trending.events, "global": global.notes,
            ]
        }

        func holding(_ event: NostrEvent) -> Set<String> {
            Set(all.filter { $0.value.contains { $0.id == event.id } }.keys)
        }
    }

    private func settle(until done: () -> Bool) async {
        for _ in 0..<100 where !done() { try? await Task.sleep(for: .milliseconds(10)) }
    }

    private func cleanly(_ body: () async throws -> Void) async rethrows {
        DeletionTracker.shared.clear()
        SafetyFilter.shared.install(.empty)
        defer { DeletionTracker.shared.clear() }
        try await body()
    }

    @Test func aDeletedPostLeavesEveryList() async throws {
        try await cleanly {
            let (gone, kept) = (try signed("gone"), try signed("kept"))
            let lists = await Lists(me, holding: [gone, kept])
            defer { lists.search.stop() }
            #expect(lists.holding(gone).count == lists.all.count)

            #expect(try await sender(taken: true).delete(gone, keypair: me))
            await settle { lists.holding(gone).isEmpty }
            #expect(lists.holding(gone).isEmpty)
            #expect(lists.holding(kept).count == lists.all.count)
        }
    }

    @Test func itStaysWhenNoRelayTookTheRequest() async throws {
        try await cleanly {
            let post = try signed("still here")
            let lists = await Lists(me, holding: [post])
            defer { lists.search.stop() }
            await #expect(throws: DeletionSender.SendError.publishFailed) {
                try await sender(taken: false).delete(post, keypair: me)
            }
            try? await Task.sleep(for: .milliseconds(100))
            #expect(lists.holding(post).count == lists.all.count)
            #expect(!DeletionTracker.shared.isDeleted(post.id))
        }
    }

    @Test func aRepostOfItLeavesToo() async throws {
        try await cleanly {
            let gone = try signed("gone")
            let lists = await Lists(me, holding: [try repost(of: gone)])
            defer { lists.search.stop() }
            // Global shows the post inside, the others the repost.
            #expect(lists.global.notes.map(\.id) == [gone.id])
            #expect(try await sender(taken: true).delete(gone, keypair: me))
            await settle { lists.all.values.allSatisfy(\.isEmpty) }
            #expect(lists.all.filter { !$0.value.isEmpty }.isEmpty)
        }
    }

    @Test func onlyItsAuthorCanRemoveIt() async throws {
        try await cleanly {
            let post = try signed("mine")
            let theirs = NostrEvent(
                id: String(repeating: "e", count: 64), pubkey: stranger, kind: 5, createdAt: 1_200,
                tags: [["e", post.id]], content: "", sig: ""
            )
            let lists = await Lists(me, holding: [post, try repost(of: post)])
            defer { lists.search.stop() }
            let before = lists.all.mapValues { $0.map(\.id) }
            NotificationCenter.default.post(
                name: .eventDeletionRecorded, object: nil, userInfo: ["eventIds": [post.id], "author": stranger]
            )
            // Without a name it's nobody's.
            NotificationCenter.default.post(name: .eventDeletionRecorded, object: nil, userInfo: ["eventIds": [post.id]])
            lists.home.applyDeletionEvent(theirs)
            try? await Task.sleep(for: .milliseconds(100))
            #expect(lists.all.mapValues { $0.map(\.id) } == before)

            // Global looks again on every load.
            await lists.global.refreshAndWait()
            #expect(lists.global.notes.map(\.id) == [post.id])
        }
    }

    @Test func globalDoesNotTakeItBackFromARelay() async throws {
        try await cleanly {
            let gone = try signed("gone")
            let lists = await Lists(me, holding: [gone, try repost(of: gone)])
            defer { lists.search.stop() }
            #expect(try await sender(taken: true).delete(gone, keypair: me))
            await settle { lists.global.notes.isEmpty }
            // The relay still has both.
            await lists.global.refreshAndWait()
            #expect(lists.global.notes.isEmpty)
            let reopened = await Lists(me, holding: [try repost(of: gone)])
            defer { reopened.search.stop() }
            #expect(reopened.global.notes.isEmpty)
        }
    }

    @Test func anOpenThreadSaysItWasDeleted() async throws {
        try await cleanly {
            let post = try signed("gone")
            let thread = ThreadViewModel(seedEventId: post.id, authorHint: me.pubkey, keypair: me)
            thread.insertStructural(post)
            thread.rebuildSlices()
            await #expect(throws: DeletionSender.SendError.publishFailed) {
                try await sender(taken: false).delete(post, keypair: me)
            }
            try? await Task.sleep(for: .milliseconds(100))
            #expect(thread.focal?.isDeleted == false)

            #expect(try await sender(taken: true).delete(post, keypair: me))
            await settle { thread.focal?.isDeleted == true }
            #expect(thread.focal?.isDeleted == true)
        }
    }
}
