import Testing
import Foundation
@testable import wisp

/// Covers the tracker side of NIP-09 deletion handling: which kind-5 `e`
/// tags record a deletion, the optional author-hint rule, and the
/// `SafetyFilter.shouldDrop` chokepoint.
///
/// Serialized: these exercise `DeletionTracker.shared`, a process-global
/// singleton, and they clear it. Run in parallel, a clear wipes another
/// test's data out from under it (upstream learned this the hard way).
@Suite(.serialized)
@MainActor
struct DeletionTests {

    private let aliceKey = TestSigner(), bobKey = TestSigner()
    private var alice: String { aliceKey.pubkey }
    private var bob: String { bobKey.pubkey }
    private let noteId = String(repeating: "1", count: 64)
    private let otherNoteId = String(repeating: "2", count: 64)

    private func event(kind: Int, pubkey: String, tags: [[String]], content: String = "") -> NostrEvent {
        (pubkey == bob ? bobKey : aliceKey).event(kind, tags: tags, content: content)
    }

    private func isDeleted(_ id: String, by author: String) -> Bool {
        DeletionTracker.shared.isDeleted(eventId: id, author: author)
    }

    // MARK: - Ingest

    @Test func ingestRecordsETagIds() {
        DeletionTracker.shared.clear()
        defer { DeletionTracker.shared.clear() }

        DeletionTracker.shared.ingest(event(kind: 5, pubkey: alice, tags: [
            ["e", noteId],
            ["k", "1"],
            ["e", otherNoteId],
            ["p", bob]
        ]))
        #expect(isDeleted(noteId, by: alice))
        #expect(isDeleted(otherNoteId, by: alice))
    }

    @Test func ingestIgnoresNonDeletionKinds() {
        // Ordinary notes carry `e` tags for threading — reading them as
        // deletion targets would mark every parent in a thread as retracted.
        DeletionTracker.shared.clear()
        defer { DeletionTracker.shared.clear() }

        #expect(!DeletionTracker.shared.ingest(event(kind: 1, pubkey: alice, tags: [["e", noteId]])))
        #expect(!isDeleted(noteId, by: alice))
    }

    @Test func ingestRejectsMismatchedAuthorHint() {
        // NIP-09: the kind-5's optional fourth `e`-tag element names the
        // deleted event's author. If present and different from the signer,
        // the request is not the author's and must be ignored.
        DeletionTracker.shared.clear()
        defer { DeletionTracker.shared.clear() }

        DeletionTracker.shared.ingest(event(kind: 5, pubkey: bob, tags: [
            ["e", noteId, "wss://relay.example.com", alice]
        ]))
        #expect(!isDeleted(noteId, by: alice))
        #expect(!isDeleted(noteId, by: bob))
    }

    @Test func ingestAcceptsMissingOrEmptyAuthorHint() {
        DeletionTracker.shared.clear()
        defer { DeletionTracker.shared.clear() }

        // Relay hint in position 2, no author hint at all.
        DeletionTracker.shared.ingest(event(kind: 5, pubkey: alice, tags: [
            ["e", noteId, "wss://relay.example.com"]
        ]))
        // Author hint present but empty.
        DeletionTracker.shared.ingest(event(kind: 5, pubkey: bob, tags: [
            ["e", otherNoteId, "", ""]
        ]))
        #expect(isDeleted(noteId, by: alice))
        #expect(isDeleted(otherNoteId, by: bob))
    }

    @Test func aRequestThatComesAgainStillCounts() async {
        DeletionTracker.shared.clear()
        defer { DeletionTracker.shared.clear() }

        let deletion = event(kind: 5, pubkey: alice, tags: [["e", noteId]])
        #expect(DeletionTracker.shared.ingest(deletion))
        #expect(DeletionTracker.shared.ingest(deletion))
        #expect(await DeletionTracker.shared.ingestBatch([deletion]).map(\.id) == [deletion.id])
        #expect(isDeleted(noteId, by: alice))
    }

    @Test func aBatchReturnsOnlyWhatCounts() async {
        DeletionTracker.shared.clear()
        defer { DeletionTracker.shared.clear() }

        let genuine = event(kind: 5, pubkey: alice, tags: [["e", noteId]])
        let unsigned = aliceKey.event(5, tags: [["e", otherNoteId]], isSigned: false)
        let note = event(kind: 1, pubkey: alice, tags: [["e", otherNoteId]])
        #expect(await DeletionTracker.shared.ingestBatch([unsigned, genuine, note]).map(\.id) == [genuine.id])
        #expect(isDeleted(noteId, by: alice))
        #expect(!isDeleted(otherNoteId, by: alice))
    }

    @Test func clearDropsEverything() {
        DeletionTracker.shared.clear()
        DeletionTracker.shared.ingest(event(kind: 5, pubkey: alice, tags: [["e", noteId]]))
        #expect(isDeleted(noteId, by: alice))
        DeletionTracker.shared.clear()
        #expect(!isDeleted(noteId, by: alice))
    }

    // MARK: - SafetyFilter chokepoint

    @Test func shouldDropHidesDeletedEvents() {
        DeletionTracker.shared.clear()
        defer { DeletionTracker.shared.clear() }

        let target = NostrEvent(
            id: noteId,
            pubkey: alice,
            kind: 1,
            createdAt: 1_700_000_000,
            tags: [],
            content: "about to be retracted",
            sig: String(repeating: "c", count: 128)
        )
        #expect(!SafetyFilter.shared.shouldDrop(event: target, context: .feed))
        DeletionTracker.shared.ingest(event(kind: 5, pubkey: alice, tags: [["e", noteId]]))
        #expect(SafetyFilter.shared.shouldDrop(event: target, context: .feed))
    }

    // MARK: - Nip09 read helpers

    @Test func deletedEventIdsReadsETags() {
        let deletion = event(kind: 5, pubkey: alice, tags: [
            ["e", noteId],
            ["k", "1"],
            ["e", otherNoteId],
            ["p", bob]
        ])
        #expect(Nip09.deletedEventIds(deletion) == [noteId, otherNoteId])
    }

    /// The helper applies the same NIP-09 rule as ingest: a hint naming
    /// someone other than the signer is not a deletion, and an empty id is
    /// not a target.
    @Test func deletedEventIdsAppliesTheAuthorHintAndSkipsEmptyIds() {
        let deletion = event(kind: 5, pubkey: alice, tags: [
            ["e", noteId, "wss://relay.example.com", alice],
            ["e", otherNoteId, "", bob],
            ["e", ""],
            ["e", noteId, "", ""],
        ])
        #expect(Nip09.deletedEventIds(deletion) == [noteId, noteId])
    }

    /// A kind-5 with mixed hints must not record the mismatched target's signer.
    @Test func ingestRecordsNoSignerForAMismatchedHint() {
        DeletionTracker.shared.clear()
        defer { DeletionTracker.shared.clear() }
        DeletionTracker.shared.ingest(event(kind: 5, pubkey: alice, tags: [
            ["e", noteId],
            ["e", otherNoteId, "wss://relay.example.com", bob],
            ["e", ""],
        ]))
        #expect(isDeleted(noteId, by: alice))
        #expect(!isDeleted(otherNoteId, by: alice))
        #expect(!isDeleted(otherNoteId, by: bob))
        #expect(!isDeleted("", by: alice))
    }

    @Test func deletedEventIdsIgnoresOtherKinds() {
        // Ordinary notes carry `e` tags for threading — reading them as deletion
        // targets would mark every parent in a thread as retracted.
        let reply = event(kind: 1, pubkey: alice, tags: [["e", noteId]])
        #expect(Nip09.deletedEventIds(reply).isEmpty)
    }

    @Test func deletionFilterConstrainsToTargetAndAuthor() {
        let filter = Nip09.deletionFilter(eventId: noteId, authors: [alice])
        #expect(filter.kinds == [Nip09.kindDeletion])
        #expect(filter.eTags == [noteId])
        #expect(filter.authors == [alice])
    }

    @Test func deletionFilterOmitsAuthorsWhenUnknown() {
        #expect(Nip09.deletionFilter(eventId: noteId, authors: nil).authors == nil)
        #expect(Nip09.deletionFilter(eventId: noteId, authors: []).authors == nil)
    }

    // MARK: - Registry attribution

    /// The signer must match the author the caller already knows. A stranger's
    /// kind-5 must not make a card claim the author retracted their note.
    @Test func strictLookupRejectsAStrangersRequest() {
        DeletionTracker.shared.clear()
        defer { DeletionTracker.shared.clear() }

        let target = "aa" + String(repeating: "0", count: 62)
        let (owner, stranger) = (alice, bob)
        #expect(DeletionTracker.shared.ingest(event(kind: 5, pubkey: stranger, tags: [["e", target]])))
        #expect(!DeletionTracker.shared.isDeleted(eventId: target, author: owner))
        #expect(DeletionTracker.shared.isDeleted(eventId: target, author: stranger))
    }

    /// An unknown author can't be matched, so the question is unanswerable —
    /// a bare `note1…` reference no relay will serve stays "not found" rather
    /// than being reported as retracted.
    @Test func strictLookupNeedsAnAuthor() {
        DeletionTracker.shared.clear()
        defer { DeletionTracker.shared.clear() }

        let target = "ee" + String(repeating: "0", count: 62)
        #expect(DeletionTracker.shared.ingest(event(kind: 5, pubkey: alice, tags: [["e", target]])))
        #expect(!DeletionTracker.shared.isDeleted(eventId: target, author: nil))
    }

    // MARK: - Author hint plumbing

    @Test func parserKeepsTheNeventAuthorHint() {
        guard let idBytes = Hex.decode(noteId), let authorBytes = Hex.decode(alice),
              let nevent = Nip19.neventEncode(
                  eventId32: Array(idBytes),
                  relays: ["wss://relay.example.com"],
                  author32: Array(authorBytes)
              ) else {
            Issue.record("could not build an nevent")
            return
        }
        let segments = ContentParser.parse(content: "look at this nostr:\(nevent)", tags: [])
        var quote: (id: String, hints: [String], author: String?)?
        for segment in segments {
            if case .nostrNote(let id, let hints, let author) = segment {
                quote = (id, hints, author)
                break
            }
        }
        #expect(quote?.id == noteId)
        #expect(quote?.hints == ["wss://relay.example.com"])
        // The hint is what lets a deletion be attributed when the note itself
        // can no longer be fetched.
        #expect(quote?.author == alice)
    }

    @Test func parserLeavesBareNoteReferencesUnattributed() {
        guard let idBytes = Hex.decode(noteId),
              let note = Nip19.noteEncode(eventId: Array(idBytes)) else {
            Issue.record("could not build a note1")
            return
        }
        let segments = ContentParser.parse(content: "nostr:\(note)", tags: [])
        var quoteCount = 0
        var authors: [String] = []
        for segment in segments {
            if case .nostrNote(_, _, let author) = segment {
                quoteCount += 1
                if let author { authors.append(author) }
            }
        }
        #expect(quoteCount == 1)
        // A bare `note1…` carries no author, so a deletion request for it can
        // never be attributed — the card stays "not found" rather than guessing.
        #expect(authors.isEmpty)
    }
}
