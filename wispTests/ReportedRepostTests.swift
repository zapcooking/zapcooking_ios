import Foundation
import Testing
@testable import wisp

/// A reported post, and any post of a reported person, stays hidden when someone
/// reposts it: with the post inside the repost or only its id, right after the
/// report and after a restart. Hermetic: a throwaway account without a key, and
/// queries are injected or never started.
@Suite(.serialized)
@MainActor
struct ReportedRepostTests {

    private let me = String(repeating: "a", count: 64)
    private let alice = String(repeating: "b", count: 64)
    private let bob = String(repeating: "c", count: 64)
    private let carol = String(repeating: "d", count: 64)

    private func note(_ id: String, by author: String, kind: Int = 1,
                      tags: [[String]] = [["t", "foodstr"]], content: String = "yummy") -> NostrEvent {
        NostrEvent(id: id, pubkey: author, kind: kind, createdAt: 1_000,
                   tags: tags, content: content, sig: String(repeating: "0", count: 128))
    }

    /// `embedded: false` is the form that only names the post.
    private func repost(_ id: String, of inner: NostrEvent, embedded: Bool = true) -> NostrEvent {
        let data = try! JSONSerialization.data(withJSONObject: [
            "id": inner.id, "pubkey": inner.pubkey, "kind": inner.kind,
            "created_at": inner.createdAt, "tags": inner.tags,
            "content": inner.content, "sig": inner.sig,
        ])
        return note(id, by: alice, kind: 6,
                    tags: [["e", inner.id], ["p", inner.pubkey], ["t", "foodstr"]],
                    content: embedded ? String(data: data, encoding: .utf8)! : "")
    }

    /// Bob's post was reported, and Carol as a person. Alice reposts all of these.
    private var reported: NostrEvent { note("bob-reported", by: bob) }
    private var other: NostrEvent { note("bob-other", by: bob) }
    private var carols: NostrEvent { note("carol-1", by: carol) }
    private var reposts: [NostrEvent] {
        [true, false].flatMap { embedded in
            let form = embedded ? "embedded" : "named"
            return [repost("reported-\(form)", of: reported, embedded: embedded),
                    repost("carols-\(form)", of: carols, embedded: embedded),
                    repost("other-\(form)", of: other, embedded: embedded)]
        }
    }
    private let kept: Set<String> = ["other-embedded", "other-named"]

    private func report() {
        ReportedContent.shared.hide(.event(reported))
        ReportedContent.shared.hide(.profile(pubkey: carol))
    }

    private func isolated(_ body: (_ account: String) async throws -> Void) async rethrows {
        let pk = "reported-repost-test-\(UUID().uuidString)"
        ReportedContent.shared.bind(activePubkey: pk)
        SafetyFilter.shared.install(.empty)
        defer {
            ReportedContent.shared.unbind()
            for key in [ReportedContent.eventIdsKey(pk), ReportedContent.coordinatesKey(pk),
                        ReportedContent.pubkeysKey(pk)] {
                UserDefaults.standard.removeObject(forKey: key)
            }
            SafetyFilter.shared.install(.empty)
        }
        try await body(pk)
    }

    /// Observers hop to the MainActor in a `Task`; give them a few turns.
    private func settle(until done: () -> Bool) async {
        for _ in 0..<100 where !done() {
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    // MARK: - Arriving after the report (home feed, profiles, hashtags, search)

    @Test func arrivingReposts_areDropped_alsoAfterARestart() async {
        await isolated { account in
            #expect(reposts.allSatisfy { !SafetyFilter.shared.shouldDrop(event: $0, context: .feed) })
            report()
            func shown() -> Set<String> {
                Set(reposts.filter { !SafetyFilter.shared.shouldDrop(event: $0, context: .feed) }.map(\.id))
            }
            #expect(shown() == kept, "no await since the report")

            ReportedContent.shared.unbind()
            SafetyFilter.shared.installLocalState()
            #expect(shown().count == reposts.count, "another account's reports don't count")
            ReportedContent.shared.bind(activePubkey: account)
            SafetyFilter.shared.installLocalState()
            #expect(shown() == kept)
            #expect(SafetyFilter.shared.dropReason(event: reposts[0], context: .feed) == .reported)
        }
    }

    @Test func aReportedPersonsKey_isFoundInAnyLetterCase() async {
        await isolated { _ in
            report()
            let upper = note("carol-2", by: carol.uppercased())
            #expect(SafetyFilter.shared.shouldDrop(event: repost("r", of: upper), context: .feed))
            #expect(SafetyFilter.shared.shouldDrop(event: repost("r", of: upper, embedded: false), context: .feed))
        }
    }

    // MARK: - On screen when the report is sent

    @Test func homeFeed_dropsReposts() async {
        await isolated { _ in
            let vm = FeedViewModel(keypair: Keypair(privkey: "", pubkey: me))
            vm.events = reposts
            report()
            await settle { vm.events.count == kept.count }
            #expect(Set(vm.events.map(\.id)) == kept)
        }
    }

    @Test func profile_dropsReposts() async {
        await isolated { _ in
            let vm = ProfileViewModel(pubkey: alice, activeUserPubkey: me)
            vm.rootNotes = reposts
            vm.sortedNotes = reposts
            report()
            await settle { vm.sortedNotes.count == kept.count }
            #expect(Set(vm.rootNotes.map(\.id)) == kept)
            #expect(Set(vm.sortedNotes.map(\.id)) == kept)
        }
    }

    // MARK: - Food feed

    /// The food feed shows the post itself, and only from a repost that holds it.
    @Test func foodFeed_dropsReposts_onScreen_onRefresh_andFromTheCache() async {
        await isolated { _ in
            func feed(cache: [NostrEvent], relay: [NostrEvent]) -> OnlyFoodFeedViewModel {
                let live = OnlyFoodFilter.live()
                return OnlyFoodFeedViewModel(
                    pubkey: me,
                    filter: OnlyFoodFilter(
                        nowSeconds: { 2_000 },
                        isUserBlocked: live.isUserBlocked,
                        containsMutedWord: { _ in false },
                        isThreadMuted: { _ in false },
                        isDeleted: live.isDeleted,
                        isWotFiltered: { _ in false }
                    ),
                    query: { _ in OnlyFoodQueryResult(events: relay, connected: true, anySent: true, eoseFired: true) },
                    seedCache: { cache },
                    persist: { _ in }
                )
            }
            let open = feed(cache: [], relay: reposts)
            await open.startAndWait()
            #expect(Set(open.notes.map(\.id)) == ["bob-reported", "carol-1", "bob-other"])
            report()
            await settle { open.notes.count == 1 }
            #expect(open.notes.map(\.id) == ["bob-other"])

            // The same post in a repost that wasn't there before.
            let again = [repost("again-1", of: reported), repost("again-2", of: carols)]
            for (cache, relay) in [([], reposts + again), (reposts + again, [])] {
                let vm = feed(cache: cache, relay: relay)
                await vm.startAndWait()
                #expect(vm.notes.map(\.id) == ["bob-other"])
            }
        }
    }

    // MARK: - What a repost is about

    @Test func innerRef_readsTheEmbeddedPost_thenTheTags() {
        let post = note("post", by: bob)
        for embedded in [true, false] {
            let ref = SafetyFilter.repostInnerRef(repost("r", of: post, embedded: embedded))
            #expect(ref.id == "post")
            #expect(ref.pubkey == bob)
        }
        let bare = SafetyFilter.repostInnerRef(note("r", by: alice, kind: 6, tags: [], content: "not a post"))
        #expect(bare.id == nil)
        #expect(bare.pubkey == nil)
    }
}
