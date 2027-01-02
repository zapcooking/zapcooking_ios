import Foundation
import ObjectBox
import Testing
@testable import wisp

/// A post that was only seen in the Pantry isn't saved, unless the member keeps it. Each test has
/// its own `EventStore`, over the test app's database. A second one with nothing in memory shows
/// what a restart finds. Every account and post is made up, and nothing reaches a relay.
@Suite(.serialized)
struct UnsavedPostsTests {
    private static let pantry = "wss://pantry.zap.cooking"
    private static let elsewhere = "wss://nos.lol"

    private final class Phone: @unchecked Sendable {
        let author = Phone.key(), me = Phone.key(), second = Phone.key()
        let pantryPosts = PantryPosts()
        let name = "unsaved-\(UUID().uuidString)"
        let defaults: UserDefaults
        let kept: KeptPosts
        let store: EventStore
        /// How often the saved recipes were asked for.
        let counter = Counter()

        init(recipesKnown: Bool = true, answer: (@Sendable (KeptPosts) -> Void)? = nil) throws {
            defaults = try #require(UserDefaults(suiteName: name))
            defaults.set([me, second], forKey: "wisp_accounts")
            let kept = KeptPosts(defaults: defaults)
            self.kept = kept
            kept.setRecipes([], known: recipesKnown)
            let counter = self.counter
            store = EventStore(pantryPosts: pantryPosts, kept: kept, defaults: defaults) {
                counter.add()
                answer?(kept)
            }
        }

        static func key() -> String { Hex.encode(Data((0..<32).map { _ in UInt8.random(in: 0...255) })) }

        func event(_ kind: Int = 1, _ words: String = UUID().uuidString, tags: [[String]] = [], by: String? = nil, signed: Bool = true) -> NostrEvent {
            let at = Int(Date().timeIntervalSince1970) - 1000, by = by ?? author
            return NostrEvent(id: NostrEvent.computeId(pubkey: by, createdAt: at, kind: kind, tags: tags, content: words), pubkey: by,
                              kind: kind, createdAt: at, tags: tags, content: words, sig: signed ? String(repeating: "0", count: 128) : "")
        }

        func recipe(_ name: String) -> NostrEvent { event(30023, tags: [["d", name], ["t", "zapcooking"]]) }
        func address(_ recipe: NostrEvent) -> String { "30023:\(recipe.pubkey):\(recipe.tags[0][1])" }

        /// As the pool does. View models drop a repeat before it reaches the store.
        func arrives(_ event: NostrEvent, _ url: String = UnsavedPostsTests.pantry, isRepeat: Bool = false) async {
            pantryPosts.arrived(event, from: url)
            if !isRepeat { await store.persist([event]) }
        }

        /// What a restart finds.
        func saved(_ event: NostrEvent) async -> Bool {
            await !EventStore(pantryPosts: PantryPosts(), kept: KeptPosts(defaults: defaults), defaults: defaults) {}
                .idsWrittenByOthers(among: [event.id], than: "").isEmpty
        }

        func soonSaved(_ event: NostrEvent) async -> Bool {
            for _ in 0..<200 {
                if await saved(event) { return true }
                try? await Task.sleep(for: .milliseconds(10))
            }
            return false
        }

        func close() async {
            for account in [author, me, second] { await store.removeByAuthor(account) }
            defaults.removePersistentDomain(forName: name)
        }
    }

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        func add() { lock.withLock { count += 1 } }
        var value: Int { lock.withLock { count } }
    }

    private func with(_ phone: Phone, _ test: (Phone) async throws -> Void) async throws {
        try #require(ObjectBoxSetup.store != nil, "hosted store not set up")
        do { try await test(phone) } catch { await phone.close(); throw error }
        await phone.close()
    }

    // MARK: Only in the Pantry

    @Test func aPostOnlyInThePantry_isReadButNotSaved() async throws {
        try await with(try Phone()) { phone in
            for kind in EventStore.postKinds.sorted() {
                let held = phone.event(kind, tags: [["d", "x"]])
                await phone.arrives(held)
                #expect(await !phone.saved(held), "kind \(kind)")
                #expect(await phone.store.eventsByIds([held.id]).map(\.id) == [held.id], "kind \(kind)")
            }
            let publicPost = phone.event(), unknown = phone.event()
            await phone.arrives(publicPost, Self.elsewhere)
            await phone.store.persist([unknown])
            #expect(await phone.saved(publicPost))
            #expect(await phone.saved(unknown))
        }
    }

    @Test(arguments: [true, false])
    func itIsSaved_onceItAlsoComesFromAnotherRelay(isRepeat: Bool) async throws {
        try await with(try Phone()) { phone in
            let post = phone.event()
            await phone.arrives(post)
            await phone.arrives(post, FeedRelay.url, isRepeat: isRepeat)
            #expect(await !phone.saved(post))
            await phone.arrives(post, Self.elsewhere, isRepeat: isRepeat)
            #expect(await phone.soonSaved(post))
            // A moment later than it's saved, when the first copy had already gone to the store.
            for _ in 0..<200 where phone.store.unsaved[post.id] != nil { try await Task.sleep(for: .milliseconds(10)) }
            #expect(phone.store.unsaved[post.id] == nil)
        }
    }

    @Test func aRepostInThePantry_isNotSaved_andAPublicOneSavesThePostInside() async throws {
        try await with(try Phone()) { phone in
            let post = phone.event()
            let inPantry = phone.event(6, post.toJSON(), tags: [["e", post.id]])
            let publicOne = phone.event(6, post.toJSON(), tags: [["e", post.id], ["p", post.pubkey]])
            await phone.arrives(post)
            await phone.arrives(inPantry)
            #expect(await !phone.saved(inPantry))
            await phone.arrives(publicOne, Self.elsewhere)
            #expect(await phone.soonSaved(post))
            #expect(await phone.saved(publicOne))
            #expect(await !phone.saved(inPantry), "it's still only in the Pantry")
        }
    }

    @Test func aChangedCopy_savesNothing() async throws {
        try await with(try Phone()) { phone in
            let post = phone.event()
            await phone.arrives(post)
            let changed = NostrEvent(id: post.id, pubkey: post.pubkey, kind: 1, createdAt: post.createdAt, tags: [], content: "other words", sig: post.sig)
            await phone.arrives(changed, Self.elsewhere, isRepeat: true)
            await phone.store.recheckUnsaved()
            #expect(await !phone.saved(post))
            #expect(await phone.store.eventsByIds([post.id]).map(\.content) == [post.content])
        }
    }

    @Test func oneThatWasDeletedSince_isNotSaved() async throws {
        try await with(try Phone()) { phone in
            let writer = TestSigner()
            let deleted = phone.event(by: writer.pubkey), removed = phone.event()
            for post in [deleted, removed] { await phone.arrives(post) }
            #expect(DeletionTracker.shared.ingest(writer.event(5, tags: [["e", deleted.id]])))
            await phone.store.remove(id: removed.id)
            for post in [deleted, removed] { await phone.arrives(post, Self.elsewhere, isRepeat: true) }
            await phone.store.recheckUnsaved()
            #expect(await !phone.saved(deleted))
            #expect(await !phone.saved(removed))
        }
    }

    @Test func oneThatWasMutedOrBlockedSince_isNotSaved() async throws {
        try await with(try Phone()) { phone in
            let word = "muted\(phone.me.prefix(12))", blocked = Phone.key(), thread = phone.event().id
            let hidden = [phone.event(1, "Soup with \(word)"), phone.event(tags: [["e", thread]]), phone.event(by: blocked)]
            let other = phone.event()
            for post in hidden + [other] { await phone.arrives(post) }
            SafetyFilter.shared.install(SafetyFilterSnapshot(
                mutedWords: [word], blockedPubkeys: [blocked], mutedThreads: [thread],
                wotEnabled: false, qualifiedNetwork: [], userPubkey: phone.me
            ))
            for post in hidden + [other] { await phone.store.keep(id: post.id) }
            SafetyFilter.shared.install(.empty)
            // Not later either, when nothing is muted any more.
            for post in hidden { await phone.arrives(post, Self.elsewhere, isRepeat: true) }
            await phone.store.recheckUnsaved()
            for post in hidden { #expect(await !phone.saved(post)) }
            #expect(await phone.saved(other))
        }
    }

    // MARK: Always saved

    @Test func theMembersOwnPosts_areSaved_ofEveryAccount() async throws {
        try await with(try Phone()) { phone in
            for own in [phone.event(by: phone.me), phone.event(30023, tags: [["d", "mine"]], by: phone.me), phone.event(by: phone.second)] {
                await phone.arrives(own)
                #expect(await phone.saved(own))
            }
        }
    }

    @Test func aPostInAList_isSaved_beforeAndAfterItIsAdded() async throws {
        try await with(try Phone()) { phone in
            let before = phone.event(), after = phone.event(), other = phone.event()
            for post in [before, other] { await phone.arrives(post) }
            phone.kept.setNotes([before.id, after.id], hasUnreadList: false)
            #expect(await phone.soonSaved(before))
            await phone.arrives(after)
            #expect(await phone.saved(after))
            #expect(await !phone.saved(other))
            // The private part of a list couldn't be read, so it may be in there.
            phone.kept.setNotes([before.id, after.id], hasUnreadList: true)
            #expect(await phone.soonSaved(other))
        }
    }

    /// Which lists count as unread, for the test above.
    @Test func onlyAPrivatePartThatCannotBeRead_isUnread() async throws {
        func account() throws -> Keypair {
            let secret = Schnorr.randomPrivkey()
            return Keypair(privkey: Hex.encode(secret), pubkey: Hex.encode(try Schnorr.xonlyPubkey(privkey32: secret)))
        }
        let me = try account(), someone = try account()
        let note = Phone.key()
        func check(_ content: String) async -> (isUnread: Bool, list: NoteList?) {
            let event = NostrEvent(id: "", pubkey: me.pubkey, kind: Nip51UserLists.kindNoteList, createdAt: 1,
                                   tags: [["d", "soups"], ["e", note]], content: content, sig: "")
            let list = await Nip51UserLists.parseNoteList(event, keypair: me)
            return (list?.hasUnreadPrivatePart ?? true, list)
        }
        func encrypted(_ words: String, by keypair: Keypair) async throws -> String {
            try await Signer.nip44Encrypt(keypair: keypair, peerPubkey: keypair.pubkey, plaintext: words)
        }
        // Read: none, emptied by another app, the public one again, and a private one.
        #expect(await !check("").isUnread)
        #expect(await !check(try await encrypted("[]", by: me)).isUnread)
        #expect(await !check(try await encrypted("[[\"e\",\"\(note)\"]]", by: me)).isUnread)
        #expect(await !check(try await encrypted("[[\"e\",\"\(Phone.key())\"]]", by: me)).isUnread)
        // Not read. The list is still shown, with its public part.
        for content in ["old?iv=format", try await encrypted("[]", by: someone), try await encrypted("junk", by: me)] {
            let (isUnread, list) = await check(content)
            #expect(isUnread)
            #expect(list?.publicNotes == [note])
        }
    }

    @Test func aSavedRecipe_isSaved_andSoIsOneThatIsPlannedOrCooked() async throws {
        try await with(try Phone()) { phone in
            let bookmarked = phone.recipe("saved"), planned = phone.recipe("planned"), other = phone.recipe("other")
            for recipe in [bookmarked, planned, other] {
                await phone.arrives(recipe)
                #expect(await !phone.saved(recipe))
            }
            phone.kept.setRecipes([phone.address(bookmarked)], known: true)
            #expect(await phone.soonSaved(bookmarked))
            await phone.store.keep(id: planned.id)
            #expect(await phone.saved(planned))
            #expect(await !phone.saved(other))
        }
    }

    @Test func whileTheSavedRecipesAreNotKnown_theyAreAskedFor() async throws {
        let answered = try Phone(recipesKnown: false) { $0.setRecipes([], known: true) }
        try await with(answered) { phone in
            let recipe = phone.recipe("other")
            await phone.arrives(recipe)
            for _ in 0..<200 where phone.counter.value == 0 { try await Task.sleep(for: .milliseconds(10)) }
            await phone.store.recheckUnsaved()
            #expect(await !phone.saved(recipe))
        }
        // Without an answer it can't be told, so it's saved.
        try await with(try Phone(recipesKnown: false)) { phone in
            let first = phone.recipe("first"), second = phone.recipe("second"), post = phone.event()
            await phone.arrives(first)
            #expect(await phone.soonSaved(first))
            await phone.arrives(second)
            #expect(await phone.saved(second))
            #expect(phone.counter.value == 1, "not asked again for each recipe")
            await phone.arrives(post)
            #expect(await !phone.saved(post), "that's only about recipes")
        }
    }

    @Test func privateReplies_andWhatNeverShowsRepost_areSaved() async throws {
        try await with(try Phone()) { phone in
            for kind in [1, 7] {
                let reply = phone.event(kind, signed: false)
                await phone.arrives(reply)
                #expect(await phone.saved(reply), "private, kind \(kind)")
            }
            for kind in [0, 7, 9735, 10012, 30003, 30004, 1018] {
                let other = phone.event(kind, "{}", tags: [["d", "x"]])
                await phone.arrives(other)
                #expect(await phone.saved(other), "kind \(kind)")
            }
        }
        // Group messages have their own store. Nourish scores, meal plans and grocery lists aren't posts.
        #expect(EventStore.postKinds.isDisjoint(with: [9, 11, 12, 30001, 30078]))
    }

    // MARK: Reading

    @Test func everyRead_includesThem() async throws {
        try await with(try Phone()) { phone in
            let root = phone.event(), recipe = phone.recipe("dinner")
            let reply = phone.event(tags: [["e", root.id, "", "reply"], ["p", phone.me]])
            for post in [root, recipe, reply] { await phone.arrives(post) }
            let store = phone.store
            #expect(await store.seedRecipes(limit: 100_000).contains { $0.id == recipe.id })
            #expect(await store.seedCache(limit: 100_000).contains { $0.id == reply.id })
            #expect(await store.seedCache(limit: 100_000, excludingEventIds: [reply.id]).allSatisfy { $0.id != reply.id })
            #expect(await store.loadOlder(before: reply.createdAt + 1, limit: 100_000).contains { $0.id == reply.id })
            #expect(await !store.loadOlder(before: reply.createdAt, limit: 100_000).contains { $0.id == reply.id })
            #expect(Set(await store.loadThreadCache(rootId: root.id).map(\.id)) == [root.id, reply.id])
            #expect(await store.loadNotifications(pubkey: phone.me, selfEventIds: []).map(\.id) == [reply.id])
            #expect(await store.loadReplyCounts(forTargetIds: [root.id]) == [root.id: 1])
            #expect(Set(await store.loadRecentByAuthor(pubkey: phone.author).map(\.id)) == [root.id, reply.id])
            #expect(await store.loadRecentByAuthor(pubkey: phone.author, kinds: [30023], limit: 5).map(\.id) == [recipe.id])
            #expect(await store.loadAddressable(kind: 30023, author: phone.author, dTag: "dinner")?.id == recipe.id)
        }
    }

    // MARK: Coming again after a restart

    @Test func aNotificationThatIsNotSaved_isAskedForAgain() async throws {
        try await with(try Phone()) { phone in
            let reply = phone.event(tags: [["p", phone.me]])
            await phone.arrives(reply)
            // A newer one that is saved would otherwise be where the next start asks from.
            let newer = NostrEvent(id: Phone.key(), pubkey: phone.author, kind: 7, createdAt: reply.createdAt + 500,
                                   tags: [["p", phone.me]], content: "+", sig: reply.sig)
            await phone.store.persist([newer])
            let restarted = EventStore(pantryPosts: PantryPosts(), kept: KeptPosts(defaults: phone.defaults), defaults: phone.defaults) {}
            #expect(await restarted.newestNotificationTimestamp(pubkey: phone.me, selfEventIds: []) == reply.createdAt)
            #expect(await restarted.newestNotificationTimestamp(pubkey: phone.second, selfEventIds: []) == nil)
        }
    }

    @Test func theFollowsFeed_asksAgainFromTheOldestOne() async throws {
        let name = "unsaved-follows-\(UUID().uuidString)", relay = "wss://a.relay.test"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let now = Int(Date().timeIntervalSince1970)
        for (unsaved, expected) in [(now - 300, now - 300), (nil, now - 100)] as [(Int?, Int)] {
            let me = Phone.key()
            let load = FollowsLoadSettle(pubkey: me, askedRelays: [relay], defaults: defaults, report: { _ in }, persist: { _ in },
                                         oldestUnsaved: { _, _ in unsaved })
            let event = NostrEvent(id: Phone.key(), pubkey: "a", kind: 1, createdAt: now - 100, tags: [], content: "", sig: "made-up")
            load.delivered(event, from: relay)
            load.answered(relayUrl: relay, streamCount: 1)
            load.consumed(event, accepted: true)
            for _ in 0..<200 where FollowsSyncCursor.load(pubkey: me, now: now, defaults: defaults) == nil {
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(FollowsSyncCursor.load(pubkey: me, now: now, defaults: defaults) == expected)
        }
        let posts = UnsavedPosts()
        posts.hold(NostrEvent(id: "x", pubkey: "a", kind: 1, createdAt: 50, tags: [], content: "", sig: "s"))
        #expect(posts.oldest(since: 40, by: ["a"]) == 50)
        #expect(posts.oldest(since: 60, by: ["a"]) == nil)
        #expect(posts.oldest(since: 40, by: ["b"]) == nil)
    }
}
