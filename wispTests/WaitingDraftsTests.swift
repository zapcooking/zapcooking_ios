import Foundation
import Testing
@testable import wisp

/// Draft edits stay on the phone until a relay has them.
@MainActor
struct WaitingDraftsTests {
    private static let a = "wss://a.test"

    private func account() throws -> Keypair {
        let priv = Schnorr.randomPrivkey()
        return Keypair(privkey: Hex.encode(priv), pubkey: Hex.encode(try Schnorr.xonlyPubkey(privkey32: priv)))
    }

    private func autosaveKey(_ me: Keypair) -> String { "compose_autosave_new_\(me.pubkey)" }

    private func clean(_ me: Keypair) {
        for key in [autosaveKey(me), DraftCopies.key(me.pubkey), WaitingDrafts.key(.edits, me.pubkey), WaitingDrafts.key(.saves, me.pubkey)] {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    private func composer(_ me: Keypair, _ relays: MemoryDraftRelays, opening draft: Nip37.Draft? = nil) -> ComposeViewModel {
        let vm = ComposeViewModel(keypair: me)
        vm.draftRelays = relays.client
        if let draft { vm.loadDraft(draft) }
        return vm
    }

    private func listed(_ me: Keypair, _ relays: MemoryDraftRelays) async -> [Nip37.Draft] {
        let vm = DraftsViewModel(keypair: me)
        vm.draftRelays = relays.client
        await vm.loadDrafts()
        let found = vm.drafts
        await vm.sendingWaiting?.value
        return found
    }

    /// A draft the relays have, as the list shows it.
    private func savedDraft(_ me: Keypair, _ relays: MemoryDraftRelays, _ text: String = "Sunday roast") async throws -> Nip37.Draft {
        let vm = composer(me, relays)
        vm.content = text
        let saved = try #require(await vm.saveDraft())
        #expect(!saved.isWaiting)
        UserDefaults.standard.removeObject(forKey: autosaveKey(me))
        return try #require(await listed(me, relays).first)
    }

    @Test func aSaveNoRelayTook_isListed_andSentLater() async throws {
        let me = try account(), relays = MemoryDraftRelays([Self.a])
        defer { clean(me) }
        let draft = try await savedDraft(me, relays)
        relays.refuses = true
        let vm = composer(me, relays, opening: draft)
        vm.content = "Sunday roast, with potatoes"
        #expect(await vm.saveDraft()?.isWaiting == true)

        let offline = await listed(me, relays)
        #expect(offline.map(\.content) == ["Sunday roast, with potatoes"])
        #expect(offline.map(\.isWaiting) == [true])

        relays.refuses = false
        await relays.client.sendWaiting(for: me, askSigner: false)
        #expect(WaitingDrafts.newest(me.pubkey).isEmpty)
        let online = await listed(me, relays)
        #expect(online.map(\.content) == ["Sunday roast, with potatoes"])
        #expect(online.map(\.isWaiting) == [false])
        #expect(online.map(\.dTag) == [draft.dTag])
    }

    @Test func sendingAgain_reusesTheSignedEvent() async throws {
        let me = try account(), relays = MemoryDraftRelays([Self.a])
        defer { clean(me) }
        relays.refuses = true
        let vm = composer(me, relays)
        vm.content = "Sunday roast"
        let id = try #require(await vm.saveDraft()).dTag
        let signed = try #require(WaitingDrafts.entries(.saves, me.pubkey)[id]?.signed.flatMap(NostrEvent.fromJSON))
        relays.refuses = false
        await relays.client.sendWaiting(for: me, askSigner: false)
        #expect(relays.published.map(\.id) == [signed.id])
    }

    /// The app was closed before the composer could save.
    @Test func editsToAnOpenedDraft_surviveARestart() async throws {
        let me = try account(), relays = MemoryDraftRelays([Self.a])
        defer { clean(me) }
        let draft = try await savedDraft(me, relays)
        let vm = composer(me, relays, opening: draft)
        #expect(vm.isAlreadySaved)
        vm.content = "Sunday roast, with potatoes"
        vm.flushLocalAutosave()
        #expect(UserDefaults.standard.object(forKey: autosaveKey(me)) == nil)

        let found = try #require(await listed(me, relays).first)
        #expect(found.content == "Sunday roast, with potatoes" && found.isWaiting)
        // Opening it and closing it again saves it.
        let next = composer(me, relays, opening: found)
        #expect(!next.isAlreadySaved)
        #expect(await next.saveDraft()?.isWaiting == false)
        #expect(await listed(me, relays).map(\.isWaiting) == [false])
    }

    @Test func discardedOrUndoneEdits_leaveTheSavedDraft() async throws {
        let me = try account(), relays = MemoryDraftRelays([Self.a])
        defer { clean(me) }
        let draft = try await savedDraft(me, relays)
        let vm = composer(me, relays, opening: draft)
        vm.content = "oops"
        vm.flushLocalAutosave()
        #expect(!WaitingDrafts.newest(me.pubkey).isEmpty)
        vm.content = draft.content
        vm.flushLocalAutosave()
        #expect(WaitingDrafts.newest(me.pubkey).isEmpty)
        vm.content = "oops"
        vm.flushLocalAutosave()
        vm.clearLocalAutosave()
        #expect(await listed(me, relays).map(\.content) == ["Sunday roast"])
    }

    @Test func discarding_keepsAnEarlierSaveThatStillWaits() async throws {
        let me = try account(), relays = MemoryDraftRelays([Self.a])
        defer { clean(me) }
        let draft = try await savedDraft(me, relays)
        relays.refuses = true
        let vm = composer(me, relays, opening: draft)
        vm.content = "second"
        _ = await vm.saveDraft()
        vm.content = "third"
        vm.flushLocalAutosave()
        #expect(await listed(me, relays).map(\.content) == ["third"])
        vm.clearLocalAutosave()
        #expect(await listed(me, relays).map(\.content) == ["second"])
    }

    @Test func aDeleteNoRelayTook_hidesTheDraft_andIsSentLater() async throws {
        let me = try account(), relays = MemoryDraftRelays([Self.a])
        defer { clean(me) }
        let draft = try await savedDraft(me, relays)
        relays.refuses = true
        let vm = composer(me, relays, opening: draft)
        vm.content = "edited"
        _ = await vm.saveDraft()
        await relays.client.delete([draft.ref], keypair: me)
        #expect(await listed(me, relays).isEmpty)
        relays.refuses = false
        await relays.client.sendWaiting(for: me, askSigner: false)
        #expect(WaitingDrafts.newest(me.pubkey).isEmpty)
        #expect(relays.published.last?.content == "")
        #expect(await listed(me, relays).isEmpty)
    }

    /// The phone was offline for months: relays would refuse what it signed then.
    @Test func aSaveThatExpiredWhileItWaited_isSignedAgain() async throws {
        let me = try account(), relays = MemoryDraftRelays([Self.a])
        defer { clean(me) }
        let old = NostrClock.now() - 100 * 86_400
        let signed = try await Signer.sign(
            keypair: me, kind: 31234, tags: [["d", "x"], ["k", "1"], ["expiration", String(old + 90 * 86_400)]], content: "x", createdAt: old
        )
        WaitingDrafts.keep(.init(dTag: "x", kind: 1, content: "hello", createdAt: old, signed: signed.toJSON()), on: .saves, me.pubkey)
        await relays.client.sendWaiting(for: me, askSigner: false)
        let sent = try #require(relays.published.first)
        #expect(relays.published.count == 1 && !Nip37.isExpired(sent))
        // It is on the phone still when the relays drop it.
        relays.stored[Self.a] = []
        #expect(await listed(me, relays).map(\.content) == ["hello"])
    }

    /// Edited here after it expired there: the same draft, not a second one.
    @Test func editingADraftTheRelaysDropped_keepsItOneDraft() async throws {
        let me = try account(), relays = MemoryDraftRelays([Self.a])
        defer { clean(me) }
        let draft = try await savedDraft(me, relays)
        relays.stored[Self.a] = []
        let vm = composer(me, relays, opening: try #require((await listed(me, relays)).first))
        #expect(vm.isAlreadySaved)
        vm.content = "Sunday roast, with potatoes"
        #expect(await vm.saveDraft()?.dTag == draft.dTag)
        #expect(await listed(me, relays).map(\.content) == ["Sunday roast, with potatoes"])
    }

    // MARK: - Changed on another device too

    /// What another device saved, or an empty copy when it deleted the draft.
    @discardableResult
    private func elsewhere(_ me: Keypair, _ relays: MemoryDraftRelays, _ dTag: String, _ text: String?, at: Int) async throws -> NostrEvent {
        var cipher = ""
        if let text {
            let json = Nip37.serializeInner(pubkeyHex: me.pubkey, innerKind: 1, content: text, tags: [], createdAt: at)
            cipher = try await Signer.nip44Encrypt(keypair: me, peerPubkey: me.pubkey, plaintext: json)
        }
        let event = try await Signer.sign(
            keypair: me, kind: 31234, tags: Nip37.wrapperTags(dTag: dTag, innerKind: 1, createdAt: at), content: cipher, createdAt: at
        )
        relays.stored[Self.a]?.append(event)
        return event
    }

    @Test(arguments: [-1, 60]) func bothVersionsAreKept_whicheverIsNewer(after: Int) async throws {
        let me = try account(), relays = MemoryDraftRelays([Self.a])
        defer { clean(me) }
        try await elsewhere(me, relays, "x", "Sunday roast", at: NostrClock.now() - 100)
        let draft = try #require(await listed(me, relays).first)
        relays.refuses = true
        let vm = composer(me, relays, opening: draft)
        vm.content = "from this phone"
        _ = await vm.saveDraft()
        let theirs = try await elsewhere(me, relays, "x", "from the other one", at: NostrClock.now() + after)

        relays.refuses = false
        let both = await listed(me, relays)
        #expect(Set(both.map(\.content)) == ["from this phone", "from the other one"])
        #expect(both.first { $0.dTag == "x" }?.content == "from the other one")
        #expect(relays.published.allSatisfy { !$0.tags.contains(["d", "x"]) })
        #expect(WaitingDrafts.newest(me.pubkey).isEmpty)
        #expect(Set(await listed(me, relays).map(\.content)) == Set(both.map(\.content)))
        #expect(await relays.client.newestWrappers(for: me)["x"]?.id == theirs.id)
    }

    /// The other device saved while the draft was open here.
    @Test func savingAnOpenedDraft_doesNotReplaceANewerVersion() async throws {
        let me = try account(), relays = MemoryDraftRelays([Self.a])
        defer { clean(me) }
        try await elsewhere(me, relays, "x", "Sunday roast", at: NostrClock.now() - 100)
        let vm = composer(me, relays, opening: try #require((await listed(me, relays)).first))
        try await elsewhere(me, relays, "x", "from the other one", at: NostrClock.now() - 50)
        vm.content = "from this phone"
        let saved = try #require(await vm.saveDraft())
        #expect(!saved.isWaiting && saved.dTag != "x" && vm.currentDraftId == saved.dTag)
        // The next save is of the same new draft, and posting deletes only that one.
        vm.content = "from this phone, longer"
        #expect(await vm.saveDraft()?.dTag == saved.dTag)
        #expect(Set(await listed(me, relays).map(\.content)) == ["from this phone, longer", "from the other one"])
        #expect(vm.takeDraftsToClear().map(\.dTag) == [saved.dTag])
    }

    /// The relay kept it, but its answer never came.
    @Test func ourOwnUnansweredSave_isNotAnotherDevices() async throws {
        let me = try account(), relays = MemoryDraftRelays([Self.a])
        defer { clean(me) }
        let draft = try await savedDraft(me, relays)
        let vm = composer(me, relays, opening: draft)
        let publish = vm.draftRelays.publish
        vm.draftRelays.publish = { _ = await publish($0, $1); return [] }
        vm.content = "second"
        #expect(await vm.saveDraft()?.isWaiting == true)
        vm.content = "third"
        #expect(await vm.saveDraft()?.isWaiting == true)
        let found = await listed(me, relays)
        #expect(found.map(\.content) == ["third"] && found.map(\.dTag) == [draft.dTag])
        #expect(WaitingDrafts.newest(me.pubkey).isEmpty)
    }

    /// Sent in the background while its composer was still open.
    @Test func ourOwnSaveThatArrivedSince_isNotAnotherDevices() async throws {
        let me = try account(), relays = MemoryDraftRelays([Self.a])
        defer { clean(me) }
        relays.refuses = true
        let vm = composer(me, relays)
        vm.content = "first"
        let id = try #require(await vm.saveDraft()).dTag
        UserDefaults.standard.removeObject(forKey: autosaveKey(me))
        let next = composer(me, relays, opening: try #require((await listed(me, relays)).first))
        relays.refuses = false
        await relays.client.sendWaiting(for: me, askSigner: false)
        next.content = "second"
        #expect(await next.saveDraft()?.dTag == id)
        #expect(await listed(me, relays).map(\.content) == ["second"])
    }

    @Test func aDraftSavedElsewhereAfterItWasDeletedHere_comesBack() async throws {
        let me = try account(), relays = MemoryDraftRelays([Self.a])
        defer { clean(me) }
        let draft = try await savedDraft(me, relays)
        relays.refuses = true
        await relays.client.delete([draft.ref], keypair: me)
        try await elsewhere(me, relays, draft.dTag, "saved again", at: NostrClock.now() + 60)
        #expect(await listed(me, relays).map(\.content) == ["saved again"])
        #expect(WaitingDrafts.newest(me.pubkey).isEmpty)
    }

    @Test func editsOfADraftDeletedElsewhere_areKept() async throws {
        let me = try account(), relays = MemoryDraftRelays([Self.a])
        defer { clean(me) }
        let draft = try await savedDraft(me, relays)
        relays.refuses = true
        let vm = composer(me, relays, opening: draft)
        vm.content = "still wanted"
        _ = await vm.saveDraft()
        let gone = try await elsewhere(me, relays, draft.dTag, nil, at: NostrClock.now() + 60)
        relays.refuses = false
        #expect(await listed(me, relays).map(\.content) == ["still wanted"])
        #expect(try #require(relays.published.last).createdAt > gone.createdAt)
        #expect(await listed(me, relays).map(\.content) == ["still wanted"])
    }

    /// Restoring the composer continues the draft that holds its text.
    @Test func theComposersOwnCopy_movesWithTheDraft() async throws {
        let me = try account(), relays = MemoryDraftRelays([Self.a])
        defer { clean(me) }
        relays.refuses = true
        let vm = composer(me, relays)
        vm.content = "from this phone"
        let id = try #require(await vm.saveDraft()).dTag
        try await elsewhere(me, relays, id, "from the other one", at: NostrClock.now() + 60)
        relays.refuses = false
        let mine = try #require(await listed(me, relays).first { $0.content == "from this phone" })
        #expect(mine.dTag != id)
        let restored = composer(me, relays)
        #expect(restored.content == "from this phone" && restored.autosaveDraftId == mine.dTag)
        #expect(restored.isAlreadySaved)
    }

    @Test func savesGoToTheSaveRelays_andDeletesToAll() async throws {
        let me = try account(), relays = MemoryDraftRelays([Self.a, "wss://private.test"])
        defer { clean(me) }
        var client = relays.client
        client.saveHomes = { _ in ["wss://private.test"] }
        let draft = Nip37.Draft(dTag: "x", innerKind: 1, content: "hello", tags: [], createdAt: 5, wrapperEventId: "")
        #expect(await client.save(draft, keypair: me).isWaiting == false)
        #expect(relays.stored[Self.a]?.isEmpty == true && relays.stored["wss://private.test"]?.count == 1)
        await client.delete([draft.ref], keypair: me)
        #expect(relays.stored[Self.a]?.count == 1 && relays.stored["wss://private.test"]?.count == 2)
    }

    @Test func editsTypedWhileASaveIsUnderWay_areKept() async throws {
        let me = try account(), relays = MemoryDraftRelays([Self.a])
        defer { clean(me) }
        let draft = try await savedDraft(me, relays)
        let vm = composer(me, relays, opening: draft)
        let publish = vm.draftRelays.publish
        vm.draftRelays.publish = { event, homes in
            vm.content = "third"
            vm.flushLocalAutosave()
            return await publish(event, homes)
        }
        vm.content = "second"
        #expect(await vm.saveDraft()?.isWaiting == false)
        #expect(!vm.isAlreadySaved)
        #expect(WaitingDrafts.newest(me.pubkey)[draft.dTag]?.content == "third")
    }

    /// No relay took the post, or the app was closed while it was going out.
    @Test func aPostThatDidNotGetOut_leavesTheEdits_andOneThatDidRemovesThem() async throws {
        let me = try account(), relays = MemoryDraftRelays([Self.a])
        defer { clean(me) }
        let draft = try await savedDraft(me, relays)
        let vm = composer(me, relays, opening: draft)
        vm.content = "final words"
        vm.clearForHandOff()
        let toClear = vm.takeDraftsToClear()
        #expect(await listed(me, relays).map(\.content) == ["final words"])
        await relays.client.delete(toClear, keypair: me)
        #expect(await listed(me, relays).isEmpty)
        #expect(WaitingDrafts.newest(me.pubkey).isEmpty)
    }

    /// Private replies are never written to the phone as text.
    @Test func aPrivateReply_isNeverKept() async throws {
        let me = try account(), relays = MemoryDraftRelays([Self.a])
        defer { clean(me) }
        let draft = try await savedDraft(me, relays)
        let vm = composer(me, relays, opening: draft)
        vm.content = "not yet private"
        vm.flushLocalAutosave()
        vm.isPrivate = true
        vm.clearLocalAutosave()
        vm.content = "secret"
        vm.flushLocalAutosave()
        #expect(await vm.saveDraft() == nil)
        #expect(WaitingDrafts.newest(me.pubkey).isEmpty)
        #expect(UserDefaults.standard.object(forKey: autosaveKey(me)) == nil)
    }

    /// A signer app that can't be reached doesn't lose the text either.
    @Test func withoutASignature_theDraftStillWaits() async throws {
        let me = try account(), relays = MemoryDraftRelays([Self.a])
        defer { clean(me) }
        let readOnly = Keypair(privkey: "", pubkey: me.pubkey)
        let draft = Nip37.Draft(dTag: "x", innerKind: 1, content: "hello", tags: [], createdAt: 5, wrapperEventId: "")
        #expect(await relays.client.save(draft, keypair: readOnly).isWaiting)
        #expect(relays.published.isEmpty)
        #expect(WaitingDrafts.entries(.saves, me.pubkey)["x"]?.content == "hello")
    }

    @Test func accountsAreSeparate_andLoggingOutForgetsTheirs() throws {
        let me = try account(), other = try account()
        defer { clean(me); clean(other) }
        for (who, text) in [(me, "mine"), (other, "theirs")] {
            for shelf in [WaitingDrafts.Shelf.edits, .saves] {
                WaitingDrafts.keep(.init(dTag: "x", kind: 1, content: text, createdAt: 1), on: shelf, who.pubkey)
            }
        }
        #expect(WaitingDrafts.newest(me.pubkey)["x"]?.content == "mine")
        NostrKey.deleteAccount(pubkey: me.pubkey)
        #expect(WaitingDrafts.newest(me.pubkey).isEmpty)
        #expect(WaitingDrafts.newest(other.pubkey)["x"]?.content == "theirs")
    }
}
