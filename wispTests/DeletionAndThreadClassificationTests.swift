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

    private let me = String(repeating: "1", count: 64)
    private let alice = String(repeating: "a", count: 64)
    private let bob = String(repeating: "b", count: 64)
    private let stranger = String(repeating: "f", count: 64)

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
        NostrEvent(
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
