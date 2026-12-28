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

    private let me = Self.person()
    private let alice = Self.person()
    private let bobsKey = TestSigner(), carolsKey = TestSigner()
    private var bob: String { bobsKey.pubkey }
    private var carol: String { carolsKey.pubkey }

    /// New for every test, so nothing saved on the simulator is about them.
    private static func person() -> String {
        (0..<32).map { _ in String(format: "%02x", Int.random(in: 0...255)) }.joined()
    }

    private func note(_ id: String, by author: String, kind: Int = 1,
                      tags: [[String]] = [["t", "foodstr"]], content: String = "yummy") -> NostrEvent {
        NostrEvent(id: id, pubkey: author, kind: kind, createdAt: 1_000,
                   tags: tags, content: content, sig: String(repeating: "0", count: 128))
    }

    /// `embedded: false` is the form that only names the post, and
    /// `named: false` the one that only holds it.
    private func repost(_ id: String, of inner: NostrEvent, embedded: Bool = true, named: Bool = true) -> NostrEvent {
        let data = try! JSONSerialization.data(withJSONObject: [
            "id": inner.id, "pubkey": inner.pubkey, "kind": inner.kind,
            "created_at": inner.createdAt, "tags": inner.tags,
            "content": inner.content, "sig": inner.sig,
        ])
        return note(id, by: alice, kind: 6,
                    tags: (named ? [["e", inner.id], ["p", inner.pubkey]] : []) + [["t", "foodstr"]],
                    content: embedded ? String(data: data, encoding: .utf8)! : "")
    }

    /// Bob's post was reported, and Carol as a person. Alice reposts all of these. They're signed:
    /// the food feed shows no other copy.
    private var reported: NostrEvent { bobsKey.event(tags: [["t", "foodstr"]], content: "yummy", at: 1_000) }
    private var other: NostrEvent { bobsKey.event(tags: [["t", "foodstr"]], content: "yummy too", at: 1_000) }
    private var carols: NostrEvent { carolsKey.event(tags: [["t", "foodstr"]], content: "yummy", at: 1_000) }
    private var reposts: [NostrEvent] {
        [("both", true, true), ("named", false, true), ("embedded", true, false)].flatMap { form, embedded, named in
            [repost("reported-\(form)", of: reported, embedded: embedded, named: named),
             repost("carols-\(form)", of: carols, embedded: embedded, named: named),
             repost("other-\(form)", of: other, embedded: embedded, named: named)]
        }
    }
    private let kept: Set<String> = ["other-both", "other-named", "other-embedded"]

    private func report() {
        ReportedContent.shared.hide(.event(reported))
        ReportedContent.shared.hide(.profile(pubkey: carol))
    }

    private func isolated(_ body: (_ account: String) async throws -> Void) async rethrows {
        await waitForAppSafetyState()
        let pk = "reported-repost-test-\(UUID().uuidString)"
        ReportedContent.shared.bind(activePubkey: pk)
        await finishFilterRebuilds()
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
            @MainActor func shown() -> Set<String> {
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

    /// Either one alone hides a repost, and the other one doesn't stand in for it.
    @Test func aReport_andTheAuthorsDeletion_areBothChecked() async {
        await isolated { _ in
            DeletionTracker.shared.clear()
            defer { DeletionTracker.shared.clear() }
            report()
            #expect(DeletionTracker.shared.ingest(bobsKey.event(Nip09.kindDeletion, tags: [["e", other.id]])))
            let ofReported = repost("r-1", of: reported), ofDeleted = repost("r-2", of: other), ofKept = repost("r-3", of: note("kept", by: alice))
            #expect(SafetyFilter.shared.dropReason(event: ofReported, context: .feed) == .reported)
            #expect(SafetyFilter.shared.dropReason(event: ofDeleted, context: .feed) == .deleted)
            #expect(SafetyFilter.shared.dropReason(event: ofKept, context: .feed) == nil)

            let reportedId = reported.id
            let filter = OnlyFoodFilter(
                nowSeconds: { 2_000 }, isUserBlocked: { _ in false }, containsMutedWord: { _ in false }, isThreadMuted: { _ in false },
                isDeleted: { $0 == reportedId }, isWotFiltered: { _ in false }
            )
            let ofOther = repost("r-4", of: bobsKey.event(tags: [["t", "foodstr"]], content: "bread", at: 1_000))
            #expect(filter.decideRepost(ofReported).decision == .deleted)
            #expect(filter.decideRepost(ofDeleted).decision == .deleted)
            #expect(filter.decideRepost(ofOther).decision == .accept)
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

    /// A home feed scrolled away from the top, with `waiting` behind the
    /// new-posts pill. Nothing is stored or fetched.
    private func feedHolding(_ waiting: [NostrEvent]) async -> FeedViewModel {
        let services = FeedViewModel.StartupServices(
            startLiveDiscovery: { _ in },
            registerSweepSource: { _ in UUID() },
            unregisterSweepSource: { _ in },
            bootstrapRelaySets: { _ in },
            pruneEventStore: { _ in },
            queryIndexers: { _ in [] },
            openFollowsSubscription: { _, id, _ in RelaySubscription(id: id) },
            ensureProfiles: { _ in [:] },
            observeMissingProfiles: { _ in },
            persistEvents: { _ in }
        )
        let vm = FeedViewModel(keypair: Keypair(privkey: "", pubkey: me), services: services)
        vm.setHoldNewPosts(true)
        for event in waiting { #expect(vm.acceptFollowsEvent(event)) }
        await settle { vm.pendingNewCount == waiting.count }
        #expect(vm.pendingNewCount == waiting.count)
        #expect(vm.events.isEmpty)
        return vm
    }

    /// Reported while the posts wait behind "new posts": they don't appear
    /// after the tap, and the number on it is right.
    @Test func homeFeed_dropsWaitingPosts() async {
        await isolated { _ in
            let vm = await feedHolding([
                repost("reported-both", of: reported),
                repost("reported-named", of: reported, embedded: false),
                repost("carols-embedded", of: carols, named: false),
                carols,
                repost("other-both", of: other),
            ])
            report()
            await settle { vm.pendingNewCount == 1 }
            #expect(vm.pendingNewCount == 1)
            #expect(vm.applyPendingNewPosts() == 1)
            #expect(vm.events.map(\.id) == ["other-both"])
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
            @MainActor func feed(cache: [NostrEvent], relay: [NostrEvent]) -> OnlyFoodFeedViewModel {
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
            #expect(Set(open.notes.map(\.id)) == [reported.id, carols.id, other.id])
            report()
            await settle { open.notes.count == 1 }
            #expect(open.notes.map(\.id) == [other.id])

            // The same post in a repost that wasn't there before.
            let again = [repost("again-1", of: reported), repost("again-2", of: carols)]
            for (cache, relay) in [([], reposts + again), (reposts + again, [])] {
                let vm = feed(cache: cache, relay: relay)
                await vm.startAndWait()
                #expect(vm.notes.map(\.id) == [other.id])
            }
        }
    }

    // MARK: - What a repost is about

    @Test func innerRef_readsTheEmbeddedPost_thenTheTags() {
        let post = note("post", by: bob)
        for (embedded, named) in [(true, true), (false, true), (true, false)] {
            let ref = SafetyFilter.repostInnerRef(repost("r", of: post, embedded: embedded, named: named))
            #expect(ref.id == "post")
            #expect(ref.pubkey == bob)
        }
        let bare = SafetyFilter.repostInnerRef(note("r", by: alice, kind: 6, tags: [], content: "not a post"))
        #expect(bare.id == nil)
        #expect(bare.pubkey == nil)
    }
}
