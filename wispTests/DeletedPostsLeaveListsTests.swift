import Foundation
import Testing
@testable import wisp

/// A post its author deletes leaves every open list as soon as the app hears of it: a member's own
/// once a relay has taken the request, and it stays when none did. Nobody else's request removes it.
///
/// Serialized: `DeletionTracker.shared` and the notifications are shared by the whole process.
@Suite(.serialized)
@MainActor
struct DeletedPostsLeaveListsTests {
    private let me: Keypair
    private let key: Data
    private let somebody = TestSigner()
    private var stranger: String { somebody.pubkey }

    init() throws {
        key = Schnorr.randomPrivkey()
        me = Keypair(privkey: Hex.encode(key), pubkey: Hex.encode(try Schnorr.xonlyPubkey(privkey32: key)))
    }

    private func signed(
        _ content: String, kind: Int = 1, at createdAt: Int = 1_000, tags: [[String]] = [["t", "foodstr"]]
    ) throws -> NostrEvent {
        try NostrEvent.sign(privkey32: key, pubkey: me.pubkey, kind: kind, createdAt: createdAt, tags: tags, content: content)
    }

    private func repost(of inner: NostrEvent) throws -> NostrEvent {
        let json = try JSONSerialization.data(withJSONObject: [
            "id": inner.id, "pubkey": inner.pubkey, "kind": inner.kind, "created_at": inner.createdAt,
            "tags": inner.tags, "content": inner.content, "sig": inner.sig,
        ])
        return somebody.event(
            6, tags: [["e", inner.id], ["p", inner.pubkey], ["t", "foodstr"]],
            content: String(decoding: json, as: UTF8.self), at: 1_100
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
            #expect(!DeletionTracker.shared.isDeleted(post))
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
            let theirs = somebody.event(5, tags: [["e", post.id]], at: 1_200)
            let lists = await Lists(me, holding: [post, try repost(of: post)])
            defer { lists.search.stop() }
            let before = lists.all.mapValues { $0.map(\.id) }
            NotificationCenter.default.post(
                name: .eventDeletionRecorded, object: nil, userInfo: ["requests": [stranger: Set([post.id])]]
            )
            lists.home.applyDeletionEvent(theirs)
            try? await Task.sleep(for: .milliseconds(100))
            #expect(lists.all.mapValues { $0.map(\.id) } == before)

            // A new Global asks again for every post.
            let reopened = await Lists(me, holding: [post, try repost(of: post)])
            defer { reopened.search.stop() }
            #expect(reopened.global.notes.map(\.id) == [post.id])
        }
    }

    /// Whichever screen it came in through: one request, or several at once.
    @Test(arguments: [false, true])
    func somebodyElsesRequest_leavesEveryListToo(inABatch: Bool) async throws {
        try await cleanly {
            let author = TestSigner()
            let tags = [["t", "foodstr"]]
            let gone = author.event(tags: tags, content: "gone", at: 1_000), kept = author.event(tags: tags, content: "kept", at: 1_000)
            let lists = await Lists(me, holding: [gone, kept])
            defer { lists.search.stop() }
            #expect(lists.holding(gone).count == lists.all.count)

            let request = author.event(5, tags: [["e", gone.id]], at: 1_200)
            if inABatch {
                let other = somebody.event(5, tags: [["e", kept.id]], at: 1_200)
                #expect(await DeletionTracker.shared.ingestBatch([other, request]).count == 2)
            } else {
                #expect(DeletionTracker.shared.ingest(request))
            }
            await settle { lists.holding(gone).isEmpty }
            #expect(lists.holding(gone).isEmpty)
            #expect(lists.holding(kept).count == lists.all.count)
        }
    }

    @Test func somebodyElsesRequest_isShownInAnOpenThread() async throws {
        try await cleanly {
            let post = try signed("dinner")
            let answer = somebody.event(tags: [["e", post.id, "", "root"], ["p", me.pubkey]], content: "gone", at: 1_100)
            let thread = ThreadViewModel(seedEventId: post.id, authorHint: me.pubkey, keypair: me)
            thread.insertStructural(post)
            thread.insertStructural(answer)
            thread.rebuildSlices()
            @MainActor func isDeleted() -> Bool? { thread.replies.first { $0.event.id == answer.id }?.isDeleted }
            #expect(isDeleted() == false)
            #expect(DeletionTracker.shared.ingest(somebody.event(5, tags: [["e", answer.id]], at: 1_200)))
            await settle { isDeleted() == true }
            #expect(isDeleted() == true && thread.focal?.isDeleted == false)
        }
    }

    @Test func somebodyElsesRequest_leavesFresh() async throws {
        try await cleanly {
            let fresh = FreshFeedViewModelTests()
            let author = try FreshFeedViewModelTests.Author()
            let now = FreshFeedViewModelTests.now
            let gone = try author.event(now - 100), kept = try author.event(now - 120)
            let rig = fresh.makeRig(center: .default)
            _ = try await fresh.start(rig, page: [gone, kept])
            await settle { rig.vm.posts.count == 2 }
            #expect(rig.vm.posts.map(\.id) == [gone.id, kept.id])

            #expect(DeletionTracker.shared.ingest(try author.event(now, kind: 5, content: "", tags: [["e", gone.id]])))
            await settle { rig.vm.posts.count == 1 }
            #expect(rig.vm.posts.map(\.id) == [kept.id])
        }
    }

    /// Deleted on another device. The Follows subscription names only the people followed.
    @Test func followsAsksForTheMembersOwnRequests() async throws {
        try await cleanly {
            let (gone, kept) = (try signed("gone"), try signed("kept"))
            let request = try signed("", kind: 5, tags: Nip09.deletionTagsForEvent(id: gone.id, kind: 1))
            var asked: [String] = [], saved: [String] = []
            let follows = FeedViewModel(keypair: me, services: FeedViewModel.StartupServices(
                startLiveDiscovery: { _ in }, registerSweepSource: { _ in UUID() }, unregisterSweepSource: { _ in },
                bootstrapRelaySets: { _ in }, pruneEventStore: { _ in }, queryIndexers: { _ in [] },
                openFollowsSubscription: { _, id, _ in RelaySubscription(id: id) },
                ensureProfiles: { _ in [:] }, observeMissingProfiles: { _ in },
                persistEvents: { saved += $0.map(\.id) },
                queryOwnDeletions: { asked.append($0); return [request] }
            ))
            follows.events = [gone, kept]
            await follows.refresh()
            await settle { follows.events.count == 1 }
            #expect(follows.events.map(\.id) == [kept.id])
            #expect(asked == [me.pubkey] && saved == [request.id])
            follows.stop()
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

    /// Global can be the first thing on screen, before anybody has read the saved requests.
    @Test func globalReadsTheSavedRequestsFirst() async throws {
        try await cleanly {
            let (gone, kept) = (try signed("gone"), try signed("kept"))
            await EventStore.shared.persist([gone, try signed("", kind: 5, tags: Nip09.deletionTagsForEvent(id: gone.id, kind: 1))])
            let global = OnlyFoodFeedViewModel(
                pubkey: me.pubkey,
                filter: OnlyFoodFilter(
                    nowSeconds: { 2_000 }, isUserBlocked: { _ in false }, containsMutedWord: { _ in false },
                    isThreadMuted: { _ in false }, isDeleted: { _ in false }, isWotFiltered: { _ in false }
                ),
                query: { _ in OnlyFoodQueryResult(events: [gone, kept], connected: true, anySent: true, eoseFired: true) },
                persist: { _ in }
            )
            await global.startAndWait()
            let mine = global.notes.filter { $0.pubkey == me.pubkey }.map(\.id)
            await EventStore.shared.removeByAuthor(me.pubkey)
            #expect(mine == [kept.id])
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

    /// Bites sends its own request and hands it over once a relay has it.
    @Test func aRequestFromBitesCountsToo() async throws {
        try await cleanly {
            let (gone, kept) = (try signed("gone", kind: 22), try signed("kept", kind: 22))
            let lists = await Lists(me, holding: [gone, kept])
            defer { lists.search.stop() }
            // Global has no videos.
            let before = lists.holding(gone)
            #expect(before == lists.holding(kept))
            #expect(before.contains("home") && before.contains("gallery") && before.contains("hashtag"))

            await DeletionSender.record(try signed("", kind: 5, tags: Nip09.deletionTagsForEvent(id: gone.id, kind: 22)))
            await settle { lists.holding(gone).isEmpty }
            #expect(lists.holding(gone).isEmpty)
            #expect(lists.holding(kept) == before)
        }
    }

    // MARK: - Lists that ask relays or the phone when they open

    /// What relays still have, deleted or not.
    private struct World {
        let note, kept, repost, poll, keptPoll: NostrEvent
        let votes: [NostrEvent]

        var posts: [NostrEvent] { [note, kept, repost, poll, keptPoll] }

        func answer(_ filter: NostrFilter) -> [NostrEvent] {
            (posts + votes).filter {
                filter.kinds?.contains($0.kind) != false && filter.ids?.contains($0.id) != false
            }
        }
    }

    private func madeUpWorld() throws -> World {
        let lastYear = try #require(memoryWindows(now: Date()).first).since + 60
        let note = try signed("gone", at: lastYear)
        let poll = try signed("gone?", kind: Nip88.kindPoll, at: lastYear)
        let keptPoll = try signed("kept?", kind: Nip88.kindPoll, at: lastYear)
        return World(
            note: note, kept: try signed("kept", at: lastYear), repost: try repost(of: note), poll: poll, keptPoll: keptPoll,
            votes: try [poll, keptPoll].map { try signed("", kind: Nip88.kindPollResponse, tags: [["e", $0.id]]) }
        )
    }

    /// Each list as it is right after it opened.
    @MainActor private final class Opened {
        let trending: TrendingFeedViewModel
        let conversation: ProfileViewModel
        let saved: NoteListFeedViewModel
        let people: PeopleListFeedViewModel
        let polls: PollsViewModel
        let memories: MemoriesViewModel

        init(_ me: Keypair, with stranger: String, _ world: World, memoriesIn defaults: UserDefaults) async throws {
            // Known already, so that nobody asks a real relay who they are.
            for pubkey in [me.pubkey, stranger] {
                ProfileRepository.shared.showUnsigned(NostrEvent(
                    id: "", pubkey: pubkey, kind: 0, createdAt: 1, tags: [], content: #"{"name":"made up"}"#, sig: ""
                ))
            }
            let query: AskRelays = { _, filter, _ in world.answer(filter) }
            let silent = ListRelays(fetch: { _, _, _ in ([], true, true) }, publish: { _, _ in true })

            trending = TrendingFeedViewModel(keypair: me, query: query)
            conversation = ProfileViewModel(pubkey: stranger, activeUserPubkey: me.pubkey, query: query)

            let notes = NoteListRepository(relays: silent)
            let noteList = try #require(await notes.createList(name: "Saved", with: world.note.id, keypair: me).list)
            for post in [world.kept, world.repost] {
                await notes.addNote(post.id, to: noteList.dTag, isPrivate: false, keypair: me)
            }
            saved = NoteListFeedViewModel(keypair: me, dTag: noteList.dTag, listRepo: notes, query: query)

            let members = PeopleListRepository(relays: silent)
            let peopleList = try #require(await members.createList(name: "People", keypair: me).list)
            await members.addMember(me.pubkey, to: peopleList.dTag, isPrivate: false, keypair: me)
            people = PeopleListFeedViewModel(keypair: me, dTag: peopleList.dTag, listRepo: members, query: query)

            polls = PollsViewModel(keypair: me, query: query)
            let notesThatDay = [world.note, world.kept]
            memories = MemoriesViewModel(pubkey: me.pubkey, repo: MemoriesRepository(
                store: MemoriesStore(defaults: defaults),
                fetch: { _ in MemoriesFetchResult(events: notesThatDay, resolvedVia: .eose) },
                relays: ["wss://one.test"],
                persistEvents: { _ in }
            ))

            // First: the others keep what they read on the phone, and this one looks there first.
            await saved.start()
            await trending.start()
            await conversation.loadTab(.conversation)
            await people.start()
            await polls.loadMine()
            await polls.loadVoted()
            await memories.load()
        }

        func holding(_ event: NostrEvent) -> Set<String> {
            let all = [
                "trending": trending.events, "conversation": conversation.conversationNotes, "saved": saved.events,
                "people": people.events, "my polls": polls.minePolls, "voted": polls.votedPolls,
                "memories": memories.groups.flatMap(\.events),
            ]
            return Set(all.filter { $0.value.contains { $0.id == event.id } }.keys)
        }
    }

    private static let noteLists: Set = ["trending", "conversation", "saved", "people", "memories"]
    private static let repostLists: Set = ["trending", "saved", "people"]
    private static let pollLists: Set = ["my polls", "voted"]

    private func withMemories(_ body: (UserDefaults) async throws -> Void) async throws {
        let suite = "deleted-posts-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            for key in ["note_lists_", "people_lists_", "note_lists_changes_", "people_lists_changes_", "profile_", "profile_ts_"] {
                UserDefaults.standard.removeObject(forKey: key + me.pubkey)
            }
        }
        try await cleanly { try await body(defaults) }
    }

    @Test func itLeavesTheListsThatAskWhenTheyOpen() async throws {
        try await withMemories { defaults in
            let world = try madeUpWorld()
            let open = try await Opened(me, with: stranger, world, memoriesIn: defaults)
            #expect(open.holding(world.note) == Self.noteLists)
            #expect(open.holding(world.repost) == Self.repostLists)
            #expect(open.holding(world.poll).isSuperset(of: Self.pollLists))

            for post in [world.note, world.poll] { #expect(try await sender(taken: true).delete(post, keypair: me)) }
            let gone = [world.note, world.repost, world.poll]
            await settle { gone.allSatisfy { open.holding($0).isEmpty } }
            for post in gone { #expect(open.holding(post).isEmpty) }
            #expect(open.holding(world.kept) == Self.noteLists)
            #expect(open.holding(world.keptPoll).isSuperset(of: Self.pollLists))
        }
    }

    /// `onThePhone`: the copy comes from the phone where a list looks there first, else from a relay.
    @Test(arguments: [false, true])
    func itDoesNotComeBackWhenTheyOpenAgain(onThePhone: Bool) async throws {
        try await withMemories { defaults in
            let world = try madeUpWorld()
            if onThePhone {
                await EventStore.shared.persist(world.posts)
                // Memories keeps today's answer.
                _ = try await Opened(me, with: stranger, world, memoriesIn: defaults)
            }
            for post in [world.note, world.poll] { #expect(try await sender(taken: true).delete(post, keypair: me)) }

            let again = try await Opened(me, with: stranger, world, memoriesIn: defaults)
            for post in [world.note, world.repost, world.poll] { #expect(again.holding(post).isEmpty) }
            #expect(again.holding(world.kept) == Self.noteLists)
            #expect(again.holding(world.keptPoll).isSuperset(of: Self.pollLists))
        }
    }

    @Test func aStrangersRequestDoesNotKeepItOut() async throws {
        try await withMemories { defaults in
            let world = try madeUpWorld()
            #expect(DeletionTracker.shared.ingest(somebody.event(5, tags: [["e", world.note.id], ["e", world.poll.id]], at: 1_200)))
            let open = try await Opened(me, with: stranger, world, memoriesIn: defaults)
            #expect(open.holding(world.note) == Self.noteLists)
            #expect(open.holding(world.repost) == Self.repostLists)
            #expect(open.holding(world.poll).isSuperset(of: Self.pollLists))
        }
    }
}
