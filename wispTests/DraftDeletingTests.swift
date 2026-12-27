import Foundation
import Testing
@testable import wisp

/// Relays held in memory, each with its own page cap.
@MainActor
final class MemoryDraftRelays {
    var stored: [String: [NostrEvent]] = [:]
    var pageCap = 200
    var refuses = false
    private(set) var published: [NostrEvent] = []

    init(_ relays: [String]) { for relay in relays { stored[relay] = [] } }

    var client: DraftRelays {
        DraftRelays(
            query: { relays, filter in
                relays.flatMap { relay in
                    (self.stored[relay] ?? [])
                        .filter { event in filter.until.map { event.createdAt <= $0 } ?? true }
                        .filter { filter.kinds?.contains($0.kind) ?? true }
                        .filter { event in filter.dTags?.contains { event.tags.contains(["d", $0]) } ?? true }
                        .sorted { $0.createdAt > $1.createdAt }
                        .prefix(min(filter.limit ?? .max, self.pageCap))
                }
            },
            publish: { event, relays in
                if self.refuses { return [] }
                self.published.append(event)
                for relay in relays { self.stored[relay, default: []].append(event) }
                return relays
            },
            homes: { _ in self.stored.keys.sorted() }
        )
    }
}

@MainActor
struct DraftDeletingTests {
    private static let a = "wss://a.test", b = "wss://b.test"

    private func account() throws -> Keypair {
        let priv = Schnorr.randomPrivkey()
        return Keypair(privkey: Hex.encode(priv), pubkey: Hex.encode(try Schnorr.xonlyPubkey(privkey32: priv)))
    }

    private func saved(_ me: Keypair, _ dTag: String, _ content: String, at: Int, kind: Int = 1, tags: [[String]] = []) async throws -> NostrEvent {
        let json = Nip37.serializeInner(pubkeyHex: me.pubkey, innerKind: kind, content: content, tags: tags, createdAt: at)
        let cipher = try await Signer.nip44Encrypt(keypair: me, peerPubkey: me.pubkey, plaintext: json)
        return try await Signer.sign(keypair: me, kind: 31234, tags: Nip37.wrapperTags(dTag: dTag, innerKind: kind, createdAt: at), content: cipher, createdAt: at)
    }

    private func deleted(_ me: Keypair, _ dTag: String, at: Int) async throws -> NostrEvent {
        try await Signer.sign(keypair: me, kind: 31234, tags: Nip37.wrapperTags(dTag: dTag, innerKind: 1, createdAt: at), content: "", createdAt: at)
    }

    private func list(_ me: Keypair, _ relays: MemoryDraftRelays) -> DraftsViewModel {
        let vm = DraftsViewModel(keypair: me)
        vm.draftRelays = relays.client
        return vm
    }

    private func draft(_ dTag: String, _ content: String, at: Int, kind: Int = 1, tags: [[String]] = []) -> Nip37.Draft {
        Nip37.Draft(dTag: dTag, innerKind: kind, content: content, tags: tags, createdAt: at, wrapperEventId: "w-\(dTag)")
    }

    // MARK: - Reading

    /// The delete is past the first page of one relay; the other still has the draft.
    @Test func aDeletePastTheFirstPage_isFound() async throws {
        let me = try account(), relays = MemoryDraftRelays([Self.a, Self.b])
        relays.pageCap = 25
        for i in 0..<60 { relays.stored[Self.a]?.append(try await deleted(me, "d\(i)", at: 1_000 + i)) }
        relays.stored[Self.a]?.append(try await deleted(me, "gone", at: 500))
        relays.stored[Self.b] = [try await saved(me, "gone", "still here", at: 400), try await saved(me, "kept", "hello", at: 300)]
        let vm = list(me, relays)
        await vm.loadDrafts()
        #expect(vm.drafts.map(\.dTag) == ["kept"])
    }

    @Test func aWholePageInOneSecond_doesNotStopTheReading() async throws {
        let me = try account(), relays = MemoryDraftRelays([Self.a])
        relays.pageCap = 25
        for i in 0..<25 { relays.stored[Self.a]?.append(try await deleted(me, "d\(i)", at: 1_000)) }
        relays.stored[Self.a]?.append(try await saved(me, "older", "hello", at: 900))
        let newest = await relays.client.newestWrappers(for: me)
        #expect(newest["older"] != nil)
    }

    /// NIP-01: relays keep the lower id, so every app has to pick that one too.
    @Test func inTheSameSecond_theLowerIdWins_andOtherPeoplesEventsAreIgnored() async throws {
        let me = try account(), someone = try account()
        let live = try await saved(me, "x", "hello", at: 10), gone = try await deleted(me, "x", at: 10)
        let lower = live.id < gone.id ? live.id : gone.id
        #expect(DraftRelays.newest([live, gone], author: me.pubkey)["x"]?.id == lower)
        #expect(DraftRelays.newest([gone, live], author: me.pubkey)["x"]?.id == lower)
        #expect(DraftRelays.newest([live, try await deleted(someone, "x", at: 99)], author: me.pubkey)["x"]?.id == live.id)
    }

    private func retraction(_ me: Keypair, _ dTag: String, at: Int) async throws -> NostrEvent {
        try await Signer.sign(keypair: me, kind: 5, tags: [["a", "31234:\(me.pubkey):\(dTag)"]], content: "", createdAt: at)
    }

    /// Another app deleted them with a request only. One was saved again since.
    @Test func aDeletionRequest_hidesTheVersionsBeforeIt() async throws {
        let me = try account(), someone = try account(), relays = MemoryDraftRelays([Self.a, Self.b])
        relays.stored[Self.a] = [
            try await saved(me, "gone", "one", at: 10), try await saved(me, "same", "two", at: 20),
            try await saved(me, "back", "three", at: 21), try await saved(me, "not mine", "four", at: 10),
        ]
        relays.stored[Self.b] = [
            try await retraction(me, "gone", at: 20), try await retraction(me, "same", at: 20),
            try await retraction(me, "back", at: 20), try await retraction(someone, "not mine", at: 99),
        ]
        let vm = list(me, relays)
        await vm.loadDrafts()
        #expect(vm.drafts.map(\.dTag) == ["back", "not mine"])
    }

    @Test func expiredDrafts_areNotListed_andAnOlderCopyDoesNotReturn() async throws {
        let me = try account(), relays = MemoryDraftRelays([Self.a, Self.b])
        let now = NostrClock.now()
        relays.stored[Self.a] = [
            try await ending(saved(me, "over", "from the web", at: 20), me, now - 5),
            try await ending(saved(me, "fine", "from the web", at: 20), me, now + 500),
        ]
        relays.stored[Self.b] = [try await saved(me, "over", "older", at: 10)]
        let vm = list(me, relays)
        await vm.loadDrafts()
        #expect(vm.drafts.map(\.dTag) == ["fine"])
    }

    /// The same event with another expiration.
    private func ending(_ event: NostrEvent, _ me: Keypair, _ time: Int) async throws -> NostrEvent {
        let tags = event.tags.filter { $0[0] != "expiration" } + [["expiration", String(time)]]
        return try await Signer.sign(keypair: me, kind: event.kind, tags: tags, content: event.content, createdAt: event.createdAt)
    }

    // MARK: - Expiration, and the phone's own copy

    private func expiration(_ event: NostrEvent) -> Int? {
        event.tags.first { $0[0] == "expiration" }.flatMap { Int($0[1]) }
    }

    @Test func everySaveAndDelete_expiresNinetyDaysLater() async throws {
        let me = try account(), relays = MemoryDraftRelays([Self.a])
        defer { UserDefaults.standard.removeObject(forKey: key(me)) }
        let vm = composer(me, relays)
        vm.content = "Sunday roast"
        #expect(await vm.saveDraft() != nil)
        vm.content = "Sunday roast, with potatoes"
        #expect(await vm.saveDraft() != nil)
        await relays.client.delete(vm.takeDraftsToClear(), keypair: me, retract: true)
        let wrappers = relays.published.filter { $0.kind == 31234 }
        #expect(wrappers.count == 3)
        for wrapper in wrappers { #expect(expiration(wrapper) == wrapper.createdAt + 90 * 86_400) }
        // Each save starts the 90 days again.
        #expect(expiration(wrappers[1])! > expiration(wrappers[0])!)
        // The deletion request stays, or a relay that missed it would bring the draft back.
        #expect(relays.published.last.map { $0.kind == 5 && expiration($0) == nil } == true)
        // Signed long after it was written: the time counts from now.
        let late = Nip37.wrapperTags(dTag: "x", innerKind: 1, createdAt: 5)
        #expect(Int(late.last![1])! >= NostrClock.now() + 90 * 86_400 - 5)
    }

    /// Saved here, or only ever opened here.
    @Test func aDraftThatExpiredOnTheRelays_isStillOnThisPhone() async throws {
        let me = try account(), relays = MemoryDraftRelays([Self.a])
        defer { UserDefaults.standard.removeObject(forKey: key(me)) }
        let vm = composer(me, relays)
        vm.content = "written here"
        let mine = try #require(await vm.saveDraft()).dTag
        relays.stored[Self.a]?.append(try await saved(me, "x", "written elsewhere", at: 20))
        await list(me, relays).loadDrafts()

        // Some relays drop an expired event, others still send it.
        let expired = try await ending(saved(me, "x", "written elsewhere", at: 20), me, NostrClock.now() - 5)
        for left in [[], [expired]] {
            relays.stored[Self.a] = left
            let later = list(me, relays)
            await later.loadDrafts()
            #expect(Set(later.drafts.map(\.content)) == ["written here", "written elsewhere"])
        }

        // Saving it again puts it back on the relays for another 90 days.
        let reopened = list(me, relays)
        await reopened.loadDrafts()
        let next = composer(me, relays)
        next.loadDraft(try #require(reopened.drafts.first { $0.dTag == mine }))
        next.content = "written here, and changed"
        #expect(await next.saveDraft()?.dTag == mine)
        let again = try #require(await relays.client.newestWrappers(for: me)[mine])
        #expect(!Nip37.isExpired(again))
        await reopened.loadDrafts()
        #expect(Set(reopened.drafts.map(\.content)) == ["written here, and changed", "written elsewhere"])
    }

    @Test func thePhonesCopy_isEncrypted_andGoesWithTheAccount() async throws {
        let me = try account(), relays = MemoryDraftRelays([Self.a])
        defer { UserDefaults.standard.removeObject(forKey: key(me)) }
        relays.stored[Self.a] = [try await saved(me, "x", "for your eyes only", at: 20, tags: [["e", "p1"], ["private-reply"]])]
        await list(me, relays).loadDrafts()
        let kept = UserDefaults.standard.dictionary(forKey: DraftCopies.key(me.pubkey)) as? [String: String]
        #expect(kept?.count == 1)
        #expect(kept?["x"]?.contains("eyes") == false && kept?["x"]?.contains("private-reply") == false)
        NostrKey.deleteAccount(pubkey: me.pubkey)
        #expect(UserDefaults.standard.object(forKey: DraftCopies.key(me.pubkey)) == nil)
    }

    /// Here, on another device in any of the ways in use, or changed there.
    @Test func thePhonesCopy_goesWhenTheDraftIsDeleted_andFollowsNewerVersions() async throws {
        let me = try account(), relays = MemoryDraftRelays([Self.a])
        defer { UserDefaults.standard.removeObject(forKey: DraftCopies.key(me.pubkey)) }
        for dTag in ["here", "empty", "request", "blank", "changed", "kept"] {
            relays.stored[Self.a]?.append(try await saved(me, dTag, "text of \(dTag)", at: 20))
        }
        let vm = list(me, relays)
        await vm.loadDrafts()
        #expect(DraftCopies.all(me.pubkey).count == 6)
        await vm.deleteDraft(dTag: "here")
        #expect(DraftCopies.all(me.pubkey)["here"] == nil)
        relays.stored[Self.a]? += [
            try await deleted(me, "empty", at: 30), try await retraction(me, "request", at: 30),
            try await saved(me, "blank", "", at: 30), try await saved(me, "changed", "newer text", at: 30),
        ]
        await vm.loadDrafts()
        #expect(Set(vm.drafts.map(\.content)) == ["newer text", "text of kept"])
        // Nothing comes back once the relays have dropped it all.
        relays.stored[Self.a] = []
        await vm.loadDrafts()
        #expect(Set(vm.drafts.map(\.content)) == ["newer text", "text of kept"])
    }

    /// The date inside an article is when it was last edited, not when it was sent.
    @Test func theWrappersDate_isTheVersion() async throws {
        let me = try account(), relays = MemoryDraftRelays([Self.a])
        let sent = NostrClock.now() + 300
        let json = Nip37.serializeInner(pubkeyHex: me.pubkey, innerKind: 30023, content: "# Stew", tags: [], createdAt: 5)
        let cipher = try await Signer.nip44Encrypt(keypair: me, peerPubkey: me.pubkey, plaintext: json)
        relays.stored[Self.a] = [try await Signer.sign(
            keypair: me, kind: 31234, tags: [["d", "x"], ["k", "30023"], ["draft-type", "recipe"]], content: cipher, createdAt: sent
        )]
        let vm = list(me, relays)
        await vm.loadDrafts()
        #expect(vm.drafts.first?.createdAt == sent)
        await vm.deleteDraft(dTag: "x")
        let blank = try #require(relays.published.first)
        #expect(blank.createdAt > sent)
        #expect(Array(blank.tags.dropLast()) == [["d", "x"], ["k", "30023"], ["draft-type", "recipe"]])
        let request = try #require(relays.published.last)
        #expect(request.kind == 5 && request.createdAt >= sent && request.createdAt < blank.createdAt)
    }

    /// The composer may hold something else by the time the draft is deleted.
    @Test func theEmptyCopy_hasTheDraftsOwnKind() async throws {
        let me = try account(), relays = MemoryDraftRelays([Self.a])
        let vm = composer(me, relays)
        vm.loadDraft(draft("x", "Best soup?", at: 5, kind: 1068, tags: [["option", "o1", "Pho"]]))
        vm.pollEnabled = false
        #expect(vm.takeDraftsToClear() == [.init(dTag: "x", kind: 1068, createdAt: 5)])
    }

    /// Saved where the account wants its drafts, deleted wherever one may be.
    @Test func drafts_goToTheSaveRelays_andDeletesToAll() async throws {
        let me = try account(), relays = MemoryDraftRelays([Self.a, Self.b])
        defer { UserDefaults.standard.removeObject(forKey: key(me)) }
        let vm = composer(me, relays)
        vm.draftRelays.saveHomes = { _ in [Self.a] }
        vm.content = "Sunday roast"
        #expect(await vm.saveDraft() != nil)
        #expect(relays.stored[Self.a]?.count == 1 && relays.stored[Self.b]?.isEmpty == true)
        await vm.draftRelays.delete(vm.takeDraftsToClear(), keypair: me)
        #expect(relays.stored[Self.a]?.count == 2 && relays.stored[Self.b]?.count == 1)
    }

    // MARK: - Deleting

    @Test func deletingFromTheList_publishesATrulyEmptyDraft_everywhere() async throws {
        let me = try account(), relays = MemoryDraftRelays([Self.a, Self.b])
        let later = NostrClock.now() + 100
        relays.stored[Self.b] = [try await saved(me, "x", "# Stew", at: later, kind: 30023, tags: [["title", "Stew"]])]
        let vm = list(me, relays)
        await vm.loadDrafts()
        await vm.deleteDraft(dTag: "x")
        #expect(vm.drafts.isEmpty)
        let blank = try #require(relays.published.first)
        #expect(blank.kind == 31234 && blank.content.isEmpty)
        #expect(Array(blank.tags.dropLast()) == [["d", "x"], ["k", "30023"]])
        #expect(blank.createdAt > later)
        let request = try #require(relays.published.last)
        #expect(request.kind == 5)
        #expect(request.tags == [["a", "31234:\(me.pubkey):x"], ["k", "31234"]])
        #expect(relays.stored[Self.a]?.count == 2)
        await vm.loadDrafts()
        #expect(vm.drafts.isEmpty)
    }

    // MARK: - Copies

    @Test func onlyRealCopies_areFolded() {
        let photo = { (url: String) in [["imeta", "url \(url)", "m image/jpeg"]] }
        let distinct = Nip37.foldCopies([
            draft("g1", "", at: 1, kind: 20, tags: photo("https://x.test/1.jpg")),
            draft("g2", "", at: 2, kind: 20, tags: photo("https://x.test/2.jpg")),
            draft("n", "yes", at: 3),
            draft("r1", "yes", at: 4, tags: [["e", "one", "", "reply"]]),
            draft("r2", "yes", at: 5, tags: [["e", "two", "", "reply"]]),
        ])
        #expect(distinct.map(\.dTag) == ["r2", "r1", "n", "g2", "g1"])

        let copies = Nip37.foldCopies([
            draft("a", "yes", at: 1, tags: [["e", "one", "wss://r.test", "reply"]]),
            draft("b", "yes ", at: 3, tags: [["e", "one", "", "reply"], ["client", "x"]]),
        ])
        #expect(copies.map(\.dTag) == ["b"])
        #expect(copies[0].olderCopies.map(\.dTag) == ["a"])
    }

    @Test func deletingADraft_deletesItsCopies() async throws {
        let me = try account(), relays = MemoryDraftRelays([Self.a])
        relays.stored[Self.a] = [try await saved(me, "a", "same", at: 1), try await saved(me, "b", "same", at: 2)]
        let vm = list(me, relays)
        await vm.loadDrafts()
        #expect(vm.drafts.map(\.dTag) == ["b"])
        await vm.deleteDraft(dTag: "b")
        await vm.loadDrafts()
        #expect(vm.drafts.isEmpty)
    }

    // MARK: - The composer's own copy

    private func composer(_ me: Keypair, _ relays: MemoryDraftRelays) -> ComposeViewModel {
        let vm = ComposeViewModel(keypair: me)
        vm.draftRelays = relays.client
        return vm
    }

    private func key(_ me: Keypair) -> String { "compose_autosave_new_\(me.pubkey)" }

    @Test func aRestoredPost_updatesItsDraft_insteadOfSavingACopy() async throws {
        let me = try account(), relays = MemoryDraftRelays([Self.a])
        defer { UserDefaults.standard.removeObject(forKey: key(me)) }
        let first = composer(me, relays)
        first.content = "Sunday roast"
        let id = try #require(await first.saveDraft()).dTag

        let second = composer(me, relays)
        #expect(second.content == "Sunday roast")
        #expect(second.isAlreadySaved)
        second.content = "Sunday roast, with potatoes"
        #expect(!second.isAlreadySaved)
        #expect(await second.saveDraft()?.dTag == id)

        let vm = list(me, relays)
        await vm.loadDrafts()
        #expect(vm.drafts.map(\.content) == ["Sunday roast, with potatoes"])
    }

    @Test func changesSinceTheLastSave_areRemembered() async throws {
        let me = try account(), relays = MemoryDraftRelays([Self.a])
        defer { UserDefaults.standard.removeObject(forKey: key(me)) }
        let first = composer(me, relays)
        first.content = "Sunday roast"
        _ = await first.saveDraft()
        let second = composer(me, relays)
        second.content += "!"
        second.flushLocalAutosave()
        #expect(!composer(me, relays).isAlreadySaved)
    }

    @Test func anEmptiedComposer_startsANewDraft() async throws {
        let me = try account(), relays = MemoryDraftRelays([Self.a])
        defer { UserDefaults.standard.removeObject(forKey: key(me)) }
        let first = composer(me, relays)
        first.content = "Sunday roast"
        let id = try #require(await first.saveDraft()).dTag
        let second = composer(me, relays)
        second.content = ""
        second.flushLocalAutosave()
        second.content = "Something else"
        #expect(await second.saveDraft()?.dTag != id)
    }

    @Test func postingARestoredPost_deletesItsDraft() async throws {
        let me = try account(), relays = MemoryDraftRelays([Self.a])
        defer { UserDefaults.standard.removeObject(forKey: key(me)) }
        let first = composer(me, relays)
        first.content = "Sunday roast"
        let id = try #require(await first.saveDraft()).dTag
        let second = composer(me, relays)
        let drafts = second.takeDraftsToClear()
        #expect(drafts.map(\.dTag) == [id])
        await relays.client.delete(drafts, keypair: me)
        let vm = list(me, relays)
        await vm.loadDrafts()
        #expect(vm.drafts.isEmpty)
    }

    /// Saved on a device whose clock is ahead, or this very second.
    @Test func postingADraft_deletesItEvenIfItsTimeIsAhead() async throws {
        let me = try account(), relays = MemoryDraftRelays([Self.a])
        let ahead = NostrClock.now() + 500
        relays.stored[Self.a] = [try await saved(me, "x", "Sunday roast", at: ahead)]
        let vm = list(me, relays)
        await vm.loadDrafts()
        let opened = composer(me, relays)
        opened.loadDraft(try #require(vm.drafts.first))
        await relays.client.delete(opened.takeDraftsToClear(), keypair: me)
        await vm.loadDrafts()
        #expect(vm.drafts.isEmpty)
    }

    @Test func deletingADraft_forgetsTheComposersCopy() async throws {
        let me = try account(), relays = MemoryDraftRelays([Self.a])
        defer { UserDefaults.standard.removeObject(forKey: key(me)) }
        let first = composer(me, relays)
        first.content = "Sunday roast"
        let id = try #require(await first.saveDraft()).dTag
        let vm = list(me, relays)
        await vm.loadDrafts()
        await vm.deleteDraft(dTag: id)
        #expect(composer(me, relays).content.isEmpty)
    }

    /// Changed on another device: the text here is old. Changes that were
    /// never saved are kept, as a post of their own.
    @Test func aNewerVersionElsewhere_replacesTheComposersCopy() async throws {
        let me = try account(), relays = MemoryDraftRelays([Self.a])
        defer { UserDefaults.standard.removeObject(forKey: key(me)) }
        let first = composer(me, relays)
        first.content = "Sunday roast"
        let id = try #require(await first.saveDraft()).dTag
        let later = NostrClock.now() + 60

        let edited = composer(me, relays)
        edited.content = "Sunday roast, unsaved words"
        edited.flushLocalAutosave()
        ComposeViewModel.forgetOutdatedAutosaves(newest: [id: later], pubkey: me.pubkey)
        let kept = composer(me, relays)
        #expect(kept.content == "Sunday roast, unsaved words")
        #expect(kept.draftIdForSave() != id)

        let second = try #require(await kept.saveDraft()).dTag
        ComposeViewModel.forgetOutdatedAutosaves(newest: [second: later], pubkey: me.pubkey)
        #expect(composer(me, relays).content.isEmpty)
    }

    /// The autosave is another post, so neither its settings nor its text may
    /// be touched by a draft opened from the list.
    @Test func openingADraft_leavesTheUnsentPostAlone() async throws {
        let me = try account(), relays = MemoryDraftRelays([Self.a])
        defer { UserDefaults.standard.removeObject(forKey: key(me)) }
        UserDefaults.standard.set(
            ["content": "unsent", "explicit": true, "scheduleAt": Date().addingTimeInterval(86_400).timeIntervalSince1970],
            forKey: key(me)
        )
        let vm = composer(me, relays)
        #expect(vm.scheduleAt != nil)
        vm.loadDraft(draft("x", "from the list", at: 1))
        #expect(vm.scheduleAt == nil && !vm.explicit)
        vm.clearLocalAutosave()
        #expect(composer(me, relays).content == "unsent")
        #expect(vm.takeDraftsToClear().map(\.dTag) == ["x"])
    }

    /// The person had already started another post when the save finished.
    @Test func aSlowSave_doesNotTouchTheNextPost() async throws {
        let me = try account(), relays = MemoryDraftRelays([Self.a])
        defer { UserDefaults.standard.removeObject(forKey: key(me)) }
        let first = composer(me, relays)
        first.content = "Sunday roast"
        let publish = first.draftRelays.publish
        first.draftRelays.publish = { event, homes in
            UserDefaults.standard.set(["content": "another post"], forKey: self.key(me))
            return await publish(event, homes)
        }
        #expect(await first.saveDraft() != nil)
        let next = composer(me, relays)
        #expect(next.content == "another post")
        #expect(next.autosaveDraftId == nil)
    }

    @Test func aFailedSave_leavesTheAutosaveWorking_andTheNextTryKeepsTheId() async throws {
        let me = try account(), relays = MemoryDraftRelays([Self.a])
        defer { UserDefaults.standard.removeObject(forKey: key(me)) }
        relays.refuses = true
        let vm = composer(me, relays)
        vm.content = "Sunday roast"
        let id = vm.draftIdForSave()
        #expect(await vm.saveDraft() == nil)
        vm.flushLocalAutosave()
        #expect(composer(me, relays).content == "Sunday roast")
        relays.refuses = false
        #expect(await vm.saveDraft()?.dTag == id)
    }

    // MARK: - Where drafts live

    private func homes(_ me: Keypair, lists: [NostrEvent], answered: Bool = true) -> (DraftHomes, () -> Int) {
        let homes = DraftHomes()
        var asked = 0
        homes.writeRelays = { _ in ["wss://write.test/", "wss://nos.lol"] }
        homes.scoredRelays = { _ in ["wss://nos.lol", "wss://scored.test"] }
        homes.findPrivateLists = { _, _ in asked += 1; return (lists, answered) }
        return (homes, { asked })
    }

    @Test func homes_arePrivateRelays_thenWriteRelays_thenTheOldOnes() async throws {
        let me = try account()
        let cipher = try await Signer.nip44Encrypt(keypair: me, peerPubkey: me.pubkey, plaintext: #"[["relay","wss://private.test"]]"#)
        let list = try await Signer.sign(keypair: me, kind: 10013, tags: [], content: cipher, createdAt: 5)
        let (found, asked) = homes(me, lists: [list])
        let expected = ["wss://private.test", "wss://write.test", "wss://nos.lol", "wss://scored.test"]
        #expect(await found.relays(for: me) == expected)
        #expect(await found.relays(for: me) == expected)
        #expect(await found.saveRelays(for: me) == ["wss://private.test"])
        #expect(asked() == 1)

        let (none, noneAsked) = homes(me, lists: [])
        #expect(await none.relays(for: me) == Array(expected.dropFirst()))
        #expect(await none.saveRelays(for: me) == ["wss://write.test", "wss://nos.lol"])
        _ = await none.relays(for: me)
        #expect(noneAsked() == 1)

        // No relay answered: that isn't the same as having no list.
        let (silent, silentAsked) = homes(me, lists: [], answered: false)
        _ = await silent.relays(for: me)
        _ = await silent.relays(for: me)
        #expect(silentAsked() == 2)
    }

    @Test func aPrivateRelayList_isReadInEveryFormInUse() {
        let event = NostrEvent(id: "l", pubkey: "me", kind: 10013, createdAt: 1, tags: [["relay", "wss://open.test"]], content: "x", sig: "")
        #expect(DraftHomes.parse(event, plaintext: #"[["relay","wss://a.test"]]"#) == ["wss://a.test", "wss://open.test"])
        #expect(DraftHomes.parse(event, plaintext: #"{"relays":["wss://a.test"]}"#) == ["wss://a.test", "wss://open.test"])
        #expect(DraftHomes.parse(event, plaintext: #"["wss://a.test"]"#) == ["wss://a.test", "wss://open.test"])
        #expect(DraftHomes.parse(event, plaintext: nil) == ["wss://open.test"])
    }
}
