import Foundation
import Testing
@testable import wisp

/// Verifies NIP-09 deletion vs. Web-of-Trust classification in `ThreadViewModel`,
/// live deletion eviction in `FeedViewModel`, and `DeletionTracker.isDeletedForEvent`.
///
/// Serialized because tests mutate process-global `DeletionTracker.shared` and
/// `SafetyFilter.shared`.
@Suite(.serialized)
@MainActor
struct DeletionAndThreadClassificationTests {

    private let keys = [TestSigner(), TestSigner(), TestSigner(), TestSigner()]
    private var me: String { keys[0].pubkey }
    private var alice: String { keys[1].pubkey }
    private var bob: String { keys[2].pubkey }
    private var stranger: String { keys[3].pubkey }

    private let noteId = String(repeating: "2", count: 64)
    private let replyId = String(repeating: "3", count: 64)
    private let repostId = String(repeating: "4", count: 64)
    private let tagOnlyRepostId = String(repeating: "5", count: 64)
    private let deletionId = String(repeating: "9", count: 64)

    private var myKeypair: Keypair {
        Keypair(privkey: String(repeating: "0", count: 64), pubkey: me)
    }

    private func makeEvent(
        id: String,
        kind: Int = 1,
        pubkey: String,
        tags: [[String]] = [],
        content: String = "hello",
        createdAt: Int = 1_700_000_000
    ) -> NostrEvent {
        // Deletion requests need a real signature, a stranger's too: without one they
        // would be ignored for that and not for who signed them.
        if kind == Nip09.kindDeletion {
            let signer = keys.first { $0.pubkey == pubkey }
            #expect(signer != nil, "no key for the signer of a deletion request")
            return (signer ?? TestSigner()).event(kind, tags: tags, content: content, at: createdAt)
        }
        return NostrEvent(
            id: id,
            pubkey: pubkey,
            kind: kind,
            createdAt: createdAt,
            tags: tags,
            content: content,
            sig: String(repeating: "c", count: 128)
        )
    }

    // MARK: - DeletionTracker.isDeletedForEvent

    @Test func isDeletedForEventEnforcesSignerMatch() {
        DeletionTracker.shared.clear()
        defer { DeletionTracker.shared.clear() }

        let forged = makeEvent(
            id: deletionId,
            kind: 5,
            pubkey: stranger,
            tags: [["e", noteId]]
        )
        DeletionTracker.shared.ingest(forged)

        // Stranger signed the kind-5, so Alice's note is NOT deleted for Alice,
        // while a note authored by Stranger with that id would be.
        #expect(!DeletionTracker.shared.isDeletedForEvent(eventId: noteId, author: alice))
        #expect(DeletionTracker.shared.isDeletedForEvent(eventId: noteId, author: stranger))

        let genuine = makeEvent(
            id: String(repeating: "8", count: 64),
            kind: 5,
            pubkey: alice,
            tags: [["e", noteId]]
        )
        DeletionTracker.shared.ingest(genuine)
        #expect(DeletionTracker.shared.isDeletedForEvent(eventId: noteId, author: alice))
    }

    // MARK: - ThreadViewModel classification

    @Test func deletedNoteFromQualifiedAuthorIsDeletedNotWotHidden() {
        DeletionTracker.shared.clear()
        SafetyFilter.shared.install(SafetyFilterSnapshot(
            mutedWords: [],
            blockedPubkeys: [],
            mutedThreads: [],
            wotEnabled: true,
            qualifiedNetwork: [alice],
            userPubkey: me
        ))
        defer {
            DeletionTracker.shared.clear()
            SafetyFilter.shared.install(.empty)
        }

        // Alice published a note and then deleted it via kind-5.
        let note = makeEvent(id: noteId, pubkey: alice, content: "retracted")
        let deletion = makeEvent(id: deletionId, kind: 5, pubkey: alice, tags: [["e", noteId]])
        DeletionTracker.shared.ingest(deletion)

        let vm = ThreadViewModel(seedEventId: noteId, authorHint: alice, keypair: myKeypair)
        vm.insertStructural(note)
        vm.rebuildSlices()

        #expect(vm.focal?.isDeleted == true)
        #expect(vm.focal?.isWotHidden == false)

        // Re-running WoT filtering must preserve the deleted state and never flip to WoT-hidden.
        vm.reapplyWotFilter()
        #expect(vm.focal?.isDeleted == true)
        #expect(vm.focal?.isWotHidden == false)
    }

    @Test func aRepostOfADeletedPostIsDropped_exceptWhereDeletionIsCheckedApart() {
        DeletionTracker.shared.clear()
        SafetyFilter.shared.install(.empty)
        defer { DeletionTracker.shared.clear() }
        // The member's own post and someone else's, both reposted by bob.
        for author in [keys[0], keys[1]] {
            let post = author.event(content: "retracted")
            let repost = keys[2].event(6, tags: [["e", post.id], ["p", post.pubkey]], content: post.toJSON())
            DeletionTracker.shared.ingest(keys[3].event(Nip09.kindDeletion, tags: [["e", post.id], ["e", repost.id]]))
            #expect(SafetyFilter.shared.dropReason(event: repost, context: .feed) == nil)
            DeletionTracker.shared.ingest(author.event(Nip09.kindDeletion, tags: [["e", post.id]]))
            #expect(SafetyFilter.shared.dropReason(event: repost, context: .feed) == .deleted)
            #expect(SafetyFilter.shared.dropReason(event: repost, context: .feed, checksDeletion: false) == nil)
            #expect(!SafetyFilter.shared.wotHides(repost))
        }
    }

    @Test func deletedNoteFromUnqualifiedAuthorStillShowsDeletedNotWotHidden() {
        DeletionTracker.shared.clear()
        SafetyFilter.shared.install(SafetyFilterSnapshot(
            mutedWords: [],
            blockedPubkeys: [],
            mutedThreads: [],
            wotEnabled: true,
            qualifiedNetwork: [bob],
            userPubkey: me
        ))
        defer {
            DeletionTracker.shared.clear()
            SafetyFilter.shared.install(.empty)
        }

        let note = makeEvent(id: noteId, pubkey: alice, content: "retracted by non-wot author")
        let deletion = makeEvent(id: deletionId, kind: 5, pubkey: alice, tags: [["e", noteId]])
        DeletionTracker.shared.ingest(deletion)

        let vm = ThreadViewModel(seedEventId: noteId, authorHint: alice, keypair: myKeypair)
        vm.insertStructural(note)
        vm.rebuildSlices()

        #expect(vm.focal?.isDeleted == true)
        #expect(vm.focal?.isWotHidden == false)

        vm.reapplyWotFilter()
        #expect(vm.focal?.isDeleted == true)
        #expect(vm.focal?.isWotHidden == false)
    }

    @Test func nonDeletedUnqualifiedNoteRemainsWotHidden() {
        DeletionTracker.shared.clear()
        SafetyFilter.shared.install(SafetyFilterSnapshot(
            mutedWords: [],
            blockedPubkeys: [],
            mutedThreads: [],
            wotEnabled: true,
            qualifiedNetwork: [bob],
            userPubkey: me
        ))
        defer {
            DeletionTracker.shared.clear()
            SafetyFilter.shared.install(.empty)
        }

        let note = makeEvent(id: noteId, pubkey: stranger, content: "not in wot")
        let vm = ThreadViewModel(seedEventId: noteId, authorHint: stranger, keypair: myKeypair)
        vm.insertStructural(note)
        vm.rebuildSlices()

        #expect(vm.focal?.isDeleted == false)
        #expect(vm.focal?.isWotHidden == true)
    }

    @Test func ownDeletedNoteIsMarkedDeleted() {
        DeletionTracker.shared.clear()
        SafetyFilter.shared.install(SafetyFilterSnapshot(
            mutedWords: [],
            blockedPubkeys: [],
            mutedThreads: [],
            wotEnabled: true,
            qualifiedNetwork: [],
            userPubkey: me
        ))
        defer {
            DeletionTracker.shared.clear()
            SafetyFilter.shared.install(.empty)
        }

        let mine = makeEvent(id: noteId, pubkey: me, content: "my deleted post")
        let deletion = makeEvent(id: deletionId, kind: 5, pubkey: me, tags: [["e", noteId]])
        DeletionTracker.shared.ingest(deletion)

        let vm = ThreadViewModel(seedEventId: noteId, authorHint: me, keypair: myKeypair)
        vm.insertStructural(mine)
        vm.rebuildSlices()

        #expect(vm.focal?.isDeleted == true)
        #expect(vm.focal?.isWotHidden == false)
    }

    @Test func liveDeletionEventMarksLoadedNoteDeletedAndIgnoresForgery() {
        DeletionTracker.shared.clear()
        SafetyFilter.shared.install(SafetyFilterSnapshot(
            mutedWords: [],
            blockedPubkeys: [],
            mutedThreads: [],
            wotEnabled: true,
            qualifiedNetwork: [bob],
            userPubkey: me
        ))
        defer {
            DeletionTracker.shared.clear()
            SafetyFilter.shared.install(.empty)
        }

        let note = makeEvent(id: noteId, pubkey: alice, content: "initially visible or wot-hidden")
        let vm = ThreadViewModel(seedEventId: noteId, authorHint: alice, keypair: myKeypair)
        vm.insertStructural(note)
        vm.rebuildSlices()
        #expect(vm.focal?.isDeleted == false)
        #expect(vm.focal?.isWotHidden == true)

        // Forged kind-5 from stranger must not mark Alice's note deleted.
        let forged = makeEvent(id: String(repeating: "7", count: 64), kind: 5, pubkey: stranger, tags: [["e", noteId]])
        vm.applyDeletionEvent(forged)
        #expect(vm.focal?.isDeleted == false)
        #expect(vm.focal?.isWotHidden == true)

        // Genuine kind-5 from Alice transitions the row to deleted and clears WoT-hidden.
        let genuine = makeEvent(id: deletionId, kind: 5, pubkey: alice, tags: [["e", noteId]])
        vm.applyDeletionEvent(genuine)
        #expect(vm.focal?.isDeleted == true)
        #expect(vm.focal?.isWotHidden == false)
    }

    @Test func revealWotHiddenShowsNoteWhileKeepingDeletedNoteHidden() {
        DeletionTracker.shared.clear()
        SafetyFilter.shared.install(SafetyFilterSnapshot(
            mutedWords: [],
            blockedPubkeys: [],
            mutedThreads: [],
            wotEnabled: true,
            qualifiedNetwork: [bob],
            userPubkey: me
        ))
        defer {
            DeletionTracker.shared.clear()
            SafetyFilter.shared.install(.empty)
        }

        let strangerNote = makeEvent(id: noteId, pubkey: stranger, content: "newcomer intro")
        let vm = ThreadViewModel(seedEventId: noteId, authorHint: stranger, keypair: myKeypair)
        vm.insertStructural(strangerNote)
        vm.rebuildSlices()
        #expect(vm.focal?.isWotHidden == true)

        vm.revealWotHidden([noteId])
        #expect(vm.focal?.isWotHidden == false)
        #expect(vm.focal?.isDeleted == false)
    }

    // MARK: - Forged deletions must not lift the WoT filter

    /// Runs `body` with WoT on and only `bob` qualified, using ids and a
    /// stranger unique to the run, since the cache path reads the shared
    /// on-disk `EventStore`.
    private func withForgedDeletion(
        _ body: (_ vm: ThreadViewModel, _ root: NostrEvent, _ reply: NostrEvent, _ forged: NostrEvent) async -> Void
    ) async {
        func uniqueId() -> String {
            (UUID().uuidString + UUID().uuidString).replacingOccurrences(of: "-", with: "").lowercased()
        }
        let spammer = uniqueId()
        let root = makeEvent(id: uniqueId(), pubkey: bob, content: "root")
        let reply = makeEvent(id: uniqueId(), pubkey: spammer, tags: [["e", root.id, "", "root"]], content: "spam")
        // A second key names the reply in a kind-5, with no author hint.
        let forged = makeEvent(id: uniqueId(), kind: 5, pubkey: stranger, tags: [["e", reply.id]])

        DeletionTracker.shared.clear()
        SafetyFilter.shared.install(SafetyFilterSnapshot(
            mutedWords: [],
            blockedPubkeys: [],
            mutedThreads: [],
            wotEnabled: true,
            qualifiedNetwork: [bob],
            userPubkey: me
        ))
        let vm = ThreadViewModel(seedEventId: root.id, authorHint: bob, keypair: myKeypair)
        await body(vm, root, reply, forged)
        DeletionTracker.shared.clear()
        SafetyFilter.shared.install(.empty)
        await EventStore.shared.removeByAuthor(spammer)
    }

    private func expectWotHidden(
        _ reply: NostrEvent, in vm: ThreadViewModel, sourceLocation: SourceLocation = #_sourceLocation
    ) {
        vm.rebuildSlices()
        let row = vm.nestedReplies.first { $0.id == reply.id }?.row
        #expect(row != nil, sourceLocation: sourceLocation)
        #expect(row?.isDeleted == false, sourceLocation: sourceLocation)
        #expect(row?.isWotHidden == true, sourceLocation: sourceLocation)
    }

    @Test func forgedDeletionBeforeStructuralInsertKeepsNoteWotHidden() async {
        await withForgedDeletion { vm, root, reply, forged in
            DeletionTracker.shared.ingest(forged)
            vm.insertStructural(root)
            vm.insertStructural(reply)
            expectWotHidden(reply, in: vm)
        }
    }

    @Test func forgedDeletionBeforeFilterReapplyKeepsNoteWotHidden() async {
        await withForgedDeletion { vm, root, reply, forged in
            vm.insertStructural(root)
            vm.insertStructural(reply)
            expectWotHidden(reply, in: vm)
            DeletionTracker.shared.ingest(forged)
            vm.reapplyWotFilter()
            expectWotHidden(reply, in: vm)
        }
    }

    @Test func forgedDeletionBeforeCacheSeedKeepsReplyWotHidden() async {
        await withForgedDeletion { vm, root, reply, forged in
            // The tree only renders once its root is held. Only the reply is
            // cached, so it must arrive through the cache loop.
            vm.insertStructural(root)
            await EventStore.shared.persist([reply])
            DeletionTracker.shared.ingest(forged)
            await vm.seedFromCache()
            expectWotHidden(reply, in: vm)
        }
    }

    @Test func forgedDeletionBeforeStreamedReplyKeepsReplyWotHidden() async {
        await withForgedDeletion { vm, root, reply, forged in
            vm.insertStructural(root)
            vm.ingestStreamed(forged, targets: [root.id])
            vm.ingestStreamed(reply, targets: [root.id])
            expectWotHidden(reply, in: vm)
        }
    }

    // MARK: - Reported replies loaded from the cache

    /// Seeds a thread from a cache holding one reply and returns its row.
    private func cachedReplyRow(
        authorQualified: Bool, reportAuthor: Bool = false, reportNote: Bool = false, isPrivate: Bool = false
    ) async -> ThreadRow? {
        func uniqueId() -> String {
            (UUID().uuidString + UUID().uuidString).replacingOccurrences(of: "-", with: "").lowercased()
        }
        let author = uniqueId()
        let root = makeEvent(id: uniqueId(), pubkey: bob, content: "root")
        let reply = makeEvent(id: uniqueId(), pubkey: author, tags: [["e", root.id, "", "root"]], content: "cached")
        if isPrivate { PrivateInteractionStore.shared.markPrivate(reply.id, for: me) }

        DeletionTracker.shared.clear()
        SafetyFilter.shared.install(SafetyFilterSnapshot(
            mutedWords: [],
            blockedPubkeys: [],
            mutedThreads: [],
            wotEnabled: true,
            qualifiedNetwork: authorQualified ? [bob, author] : [bob],
            userPubkey: me,
            reportedEventIds: reportNote ? [reply.id] : [],
            reportedPubkeys: reportAuthor ? [author] : []
        ))
        let vm = ThreadViewModel(seedEventId: root.id, authorHint: bob, keypair: myKeypair)
        vm.insertStructural(root)
        await EventStore.shared.persist([reply])
        await vm.seedFromCache()
        vm.rebuildSlices()
        let row = vm.nestedReplies.first { $0.id == reply.id }?.row
        SafetyFilter.shared.install(.empty)
        await EventStore.shared.removeByAuthor(author)
        return row
    }

    /// `isWotHidden` is what offers "Show", so a reported reply must not set it.
    @Test func cachedReplyFromReportedUnqualifiedAuthorIsBlockedWithNoReveal() async {
        let row = await cachedReplyRow(authorQualified: false, reportAuthor: true)
        #expect(row?.isBlocked == true)
        #expect(row?.isWotHidden == false)
    }

    @Test func cachedReplyFromReportedQualifiedAuthorIsBlockedWithNoReveal() async {
        let row = await cachedReplyRow(authorQualified: true, reportAuthor: true)
        #expect(row?.isBlocked == true)
        #expect(row?.isWotHidden == false)
    }

    @Test func cachedReportedReplyFromUnreportedAuthorIsBlockedWithNoReveal() async {
        let row = await cachedReplyRow(authorQualified: true, reportNote: true)
        #expect(row?.isBlocked == true)
        #expect(row?.isWotHidden == false)
    }

    @Test func cachedPrivateReplyFromReportedAuthorStillShows() async {
        let row = await cachedReplyRow(authorQualified: false, reportAuthor: true, isPrivate: true)
        #expect(row != nil)
        #expect(row?.isPrivate == true)
        #expect(row?.isBlocked == false)
        #expect(row?.isWotHidden == false)
    }

    // MARK: - FeedViewModel live deletion eviction

    @Test func feedEvictsDeletedNoteAndRepostsOnlyForMatchingAuthor() throws {
        DeletionTracker.shared.clear()
        defer { DeletionTracker.shared.clear() }

        let note = makeEvent(id: noteId, pubkey: alice, content: "original note")
        let embeddedDict: [String: Any] = [
            "id": note.id,
            "pubkey": note.pubkey,
            "created_at": note.createdAt,
            "kind": note.kind,
            "tags": note.tags,
            "content": note.content,
            "sig": note.sig
        ]
        let embeddedData = try JSONSerialization.data(withJSONObject: embeddedDict)
        let embeddedJson = String(data: embeddedData, encoding: .utf8) ?? ""
        let embeddedRepost = makeEvent(
            id: repostId,
            kind: 6,
            pubkey: bob,
            tags: [["e", noteId], ["p", alice]],
            content: embeddedJson,
            createdAt: 1_700_000_010
        )
        let tagOnlyRepost = makeEvent(
            id: tagOnlyRepostId,
            kind: 6,
            pubkey: bob,
            tags: [["e", noteId], ["p", alice]],
            content: "",
            createdAt: 1_700_000_020
        )
        let unrelated = makeEvent(
            id: replyId,
            pubkey: bob,
            content: "unrelated",
            createdAt: 1_700_000_030
        )

        let vm = FeedViewModel(keypair: myKeypair)
        vm.events = [unrelated, tagOnlyRepost, embeddedRepost, note]

        // Forged kind-5 by stranger must NOT evict Alice's note or reposts of it.
        let forged = makeEvent(id: String(repeating: "6", count: 64), kind: 5, pubkey: stranger, tags: [["e", noteId]])
        vm.applyDeletionEvent(forged)
        #expect(vm.events.map(\.id) == [replyId, tagOnlyRepostId, repostId, noteId])

        // Genuine kind-5 by Alice evicts the note AND both reposts, keeping unrelated posts.
        let genuine = makeEvent(id: deletionId, kind: 5, pubkey: alice, tags: [["e", noteId]])
        vm.applyDeletionEvent(genuine)
        #expect(vm.events.map(\.id) == [replyId])
    }
}
