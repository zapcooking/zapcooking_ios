import Foundation
import Testing
@testable import wisp

/// What `NotificationRepository.ingest` accepts as "engagement on something
/// of mine", and what it remembers about events it turned away.
///
/// Reactions, reposts, zaps and poll votes are only notified when the id in
/// their `e` tag is in `selfEventIds`. That set is a bounded, periodically
/// refreshed list of the user's recent notes, so anything outside it — a
/// recipe, a picture or video post, a post made on another client a minute
/// ago — is not recognised. Worse, the event is marked seen before it is
/// classified, so once the set does learn the target the re-delivered event
/// is rejected as a duplicate for the rest of the session.
///
/// Every case drives a fresh `NotificationRepository` rather than `.shared`
/// (see `NotificationSubThreadSuppressionTests`: the hosted app re-binds the
/// shared one under a test). `SafetyFilter` is global, so each case installs
/// its own empty snapshot. Rows are looked up by the fixture's own event id.
@Suite(.serialized)
@MainActor
struct NotificationOwnershipTests {

    // MARK: - Fixtures

    /// A unique 64-character lowercase hex string, usable as a pubkey or id.
    private func hex() -> String {
        (UUID().uuidString + UUID().uuidString)
            .replacingOccurrences(of: "-", with: "").lowercased()
    }

    private func event(kind: Int, pubkey: String, tags: [[String]], content: String = "") -> NostrEvent {
        NostrEvent(id: hex(), pubkey: pubkey, kind: kind,
                   createdAt: Int(Date().timeIntervalSince1970),
                   tags: tags, content: content, sig: "")
    }

    /// A zap receipt signed by an LN service on behalf of `sender`.
    private func zapReceipt(sender: String, tags: [[String]]) -> NostrEvent {
        event(kind: 9735, pubkey: hex(), tags: tags + [
            ["description", #"{"pubkey":"\#(sender)","content":"","tags":[]}"#]
        ])
    }

    private func repository(me: String, selfEventIds: Set<String> = []) -> NotificationRepository {
        let repo = NotificationRepository()
        repo.bind(activePubkey: me)
        repo.selfEventIds = selfEventIds
        return repo
    }

    private func row(_ repo: NotificationRepository, for event: NostrEvent) -> FlatNotificationItem? {
        repo.flatItems.first { $0.id == event.id }
    }

    private func blockedSnapshot(_ blocked: Set<String>) -> SafetyFilterSnapshot {
        SafetyFilterSnapshot(
            mutedWords: [], blockedPubkeys: blocked, mutedThreads: [],
            wotEnabled: false, qualifiedNetwork: [], userPubkey: ""
        )
    }

    // MARK: - Finding 3: seen before classify

    /// A reaction to a note the app has not learned yet (posted from the web,
    /// Android or the scheduler) is turned away — and must be accepted when
    /// it is delivered again after the note is known.
    @Test func reaction_turnedAwayBeforeItsTargetIsKnown_notifiesWhenRedelivered() throws {
        SafetyFilter.shared.install(.empty)
        defer { SafetyFilter.shared.install(.empty) }
        let me = hex(), note = hex()
        let repo = repository(me: me)
        let reaction = event(kind: 7, pubkey: hex(), tags: [["e", note], ["p", me]], content: "+")

        #expect(repo.ingest(reaction, relayUrl: "", persist: false) == false)
        repo.selfEventIds = [note]
        #expect(repo.ingest(reaction, relayUrl: "", persist: false) == true,
                "the first, unclassified delivery must not have taken a seen slot")
        let item = try #require(row(repo, for: reaction))
        #expect(item.kind == .reaction)
        #expect(item.referencedEventId == note)
    }

    @Test func repost_turnedAwayBeforeItsTargetIsKnown_notifiesWhenRedelivered() throws {
        SafetyFilter.shared.install(.empty)
        defer { SafetyFilter.shared.install(.empty) }
        let me = hex(), note = hex()
        let repo = repository(me: me)
        let repost = event(kind: 6, pubkey: hex(), tags: [["e", note], ["p", me]])

        #expect(repo.ingest(repost, relayUrl: "", persist: false) == false)
        repo.selfEventIds = [note]
        #expect(repo.ingest(repost, relayUrl: "", persist: false) == true)
        let item = try #require(row(repo, for: repost))
        #expect(item.kind == .repost)
    }

    @Test func pollVote_turnedAwayBeforeItsPollIsKnown_notifiesWhenRedelivered() throws {
        SafetyFilter.shared.install(.empty)
        defer { SafetyFilter.shared.install(.empty) }
        let me = hex(), poll = hex()
        let repo = repository(me: me)
        let vote = event(kind: Nip88.kindPollResponse, pubkey: hex(),
                         tags: [["e", poll], ["p", me], ["response", "opt1"]])

        #expect(repo.ingest(vote, relayUrl: "", persist: false) == false)
        repo.selfEventIds = [poll]
        #expect(repo.ingest(vote, relayUrl: "", persist: false) == true)
        let item = try #require(repo.flatItems.first { $0.id == "poll-votes:\(poll)" })
        #expect(item.kind == .pollVote)
    }

    /// The model the fix copies: a zap receipt already takes its seen slot
    /// only after it classifies. Passes on main.
    @Test func zap_turnedAwayBeforeItsTargetIsKnown_alreadyNotifiesWhenRedelivered() throws {
        SafetyFilter.shared.install(.empty)
        defer { SafetyFilter.shared.install(.empty) }
        let me = hex(), note = hex()
        let repo = repository(me: me)
        let receipt = zapReceipt(sender: hex(), tags: [["p", me], ["e", note]])

        #expect(repo.ingest(receipt, relayUrl: "", persist: false) == false)
        repo.selfEventIds = [note]
        #expect(repo.ingest(receipt, relayUrl: "", persist: false) == true)
        let item = try #require(row(repo, for: receipt))
        #expect(item.kind == .zap)
    }

    /// A gate drop takes no seen slot either. A comment that answers a
    /// blocked person's reply under my note is dropped; once that person is
    /// unblocked, the same comment delivered again notifies.
    @Test func reply_droppedByTheBlockedParentGate_notifiesAfterTheBlockIsLifted() throws {
        let me = hex(), note = hex(), blockedAuthor = hex(), blockedReply = hex()
        let repo = repository(me: me, selfEventIds: [note])
        SafetyFilter.shared.install(blockedSnapshot([blockedAuthor]))
        defer { SafetyFilter.shared.install(.empty) }

        let comment = event(kind: Nip22.kindComment, pubkey: hex(), tags: [
            ["E", note, "", me], ["K", "1"], ["P", me],
            ["e", blockedReply, "", blockedAuthor], ["k", "1111"], ["p", blockedAuthor],
        ])
        #expect(repo.ingest(comment, relayUrl: "", persist: false) == false,
                "premise: the blocked-parent gate drops it")

        SafetyFilter.shared.install(.empty)
        #expect(repo.ingest(comment, relayUrl: "", persist: false) == true,
                "a gate drop must not have taken a seen slot")
        let item = try #require(row(repo, for: comment))
        #expect(item.kind == .reply)
    }

    /// Guard: an event that did classify is still deduplicated.
    @Test func classifiedReaction_deliveredTwice_notifiesOnce() throws {
        SafetyFilter.shared.install(.empty)
        defer { SafetyFilter.shared.install(.empty) }
        let me = hex(), note = hex()
        let repo = repository(me: me, selfEventIds: [note])
        let reaction = event(kind: 7, pubkey: hex(), tags: [["e", note], ["p", me]], content: "+")

        #expect(repo.ingest(reaction, relayUrl: "", persist: false) == true)
        #expect(repo.ingest(reaction, relayUrl: "", persist: false) == false)
        #expect(repo.flatItems.filter { $0.id == reaction.id }.count == 1)
    }

    /// Guard: the same for a zap receipt.
    @Test func classifiedZap_deliveredTwice_notifiesOnce() throws {
        SafetyFilter.shared.install(.empty)
        defer { SafetyFilter.shared.install(.empty) }
        let me = hex(), note = hex()
        let repo = repository(me: me, selfEventIds: [note])
        let receipt = zapReceipt(sender: hex(), tags: [["p", me], ["e", note]])

        #expect(repo.ingest(receipt, relayUrl: "", persist: false) == true)
        #expect(repo.ingest(receipt, relayUrl: "", persist: false) == false)
        #expect(repo.flatItems.filter { $0.id == receipt.id }.count == 1)
    }

    // MARK: - Effects fire once

    /// Turning an unclassified event away without a seen slot must not let
    /// it reach the sound / haptic path more than once: nothing fires while
    /// the target is unknown, and exactly one arrival fires after it is
    /// learned, however many times the relays deliver the event.
    @Test func redeliveredEvents_reachTheEffectPathExactlyOnce() {
        SafetyFilter.shared.install(.empty)
        defer { SafetyFilter.shared.install(.empty) }
        let me = hex(), note = hex(), poll = hex()
        let repo = repository(me: me)
        let reaction = event(kind: 7, pubkey: hex(), tags: [["e", note], ["p", me]], content: "+")
        let repost = event(kind: 6, pubkey: hex(), tags: [["e", note], ["p", me]])
        let receipt = zapReceipt(sender: hex(), tags: [["p", me], ["e", note]])
        let vote = event(kind: Nip88.kindPollResponse, pubkey: hex(),
                         tags: [["e", poll], ["p", me], ["response", "opt1"]])
        let all = [reaction, repost, receipt, vote]
        // The probe carries the arriving item, so a vote reports under its
        // own event id rather than the consolidated row's.
        let rowIds = all.map(\.id)

        var fired: [String: Int] = [:]
        repo.effectProbe = { fired[$0.id, default: 0] += 1 }
        defer { repo.effectProbe = nil }

        for _ in 0..<3 { for e in all { _ = repo.ingest(e, relayUrl: "") } }
        #expect(fired.isEmpty, "nothing may fire while the target is unknown")

        repo.selfEventIds = [note, poll]
        for _ in 0..<3 { for e in all { _ = repo.ingest(e, relayUrl: "") } }
        for id in rowIds {
            #expect(fired[id] == 1, "event \(id) fired \(fired[id] ?? 0) times")
        }
        #expect(fired.count == rowIds.count)
    }

    // MARK: - Guards: the three SafetyTests cases, on a private repository
    //
    // `SafetyTests` asserts these on `NotificationRepository.shared` and
    // three of them fail on the Mac Studio (issue #57). The same assertions
    // here, on an instance nothing else observes, pin the behaviour itself.

    /// `SafetyTests/notificationDropsReplyInBlockedSubThread`.
    @Test func guard_replyInABlockedSubThread_drops_andAReplyToMyNoteStillNotifies() {
        let me = hex(), myNote = hex(), bob = hex(), alice = hex()
        let repo = repository(me: me, selfEventIds: [myNote])
        SafetyFilter.shared.install(.empty)
        defer { SafetyFilter.shared.install(.empty) }

        let bobReply = event(kind: 1, pubkey: bob, tags: [["e", myNote, "", "root"], ["p", me]])
        #expect(repo.ingest(bobReply, relayUrl: "", persist: false) == true)

        SafetyFilter.shared.install(SafetyFilterSnapshot(
            mutedWords: [], blockedPubkeys: [bob], mutedThreads: [],
            wotEnabled: false, qualifiedNetwork: [], userPubkey: me
        ))
        let blockedSubThread = event(kind: 1, pubkey: alice, tags: [
            ["e", myNote, "", "root"], ["e", bobReply.id, "", "reply"], ["p", me], ["p", bob],
        ])
        #expect(repo.ingest(blockedSubThread, relayUrl: "", persist: false) == false)

        let replyToMyNote = event(kind: 1, pubkey: alice,
                                  tags: [["e", myNote, "", "reply"], ["p", me], ["p", bob]])
        #expect(repo.ingest(replyToMyNote, relayUrl: "", persist: false) == true)
        #expect(row(repo, for: replyToMyNote) != nil)
        #expect(row(repo, for: blockedSubThread) == nil)
    }

    /// `SafetyTests/notificationIngestZapJudgedByResolvedActor`.
    @Test func guard_zapIsJudgedByItsResolvedSender_andADroppedReceiptTakesNoSeenSlot() {
        let me = hex(), myNote = hex(), friend = hex(), stranger = hex()
        SafetyFilter.shared.install(SafetyFilterSnapshot(
            mutedWords: [], blockedPubkeys: [], mutedThreads: [],
            wotEnabled: true, qualifiedNetwork: [friend], userPubkey: me
        ))
        defer { SafetyFilter.shared.install(.empty) }
        let repo = repository(me: me, selfEventIds: [myNote])

        let strangerReceipt = zapReceipt(sender: stranger, tags: [["p", me], ["e", myNote]])
        let friendReceipt = zapReceipt(sender: friend, tags: [["p", me], ["e", myNote]])
        #expect(repo.ingest(strangerReceipt, relayUrl: "", persist: false) == false)
        #expect(repo.ingest(friendReceipt, relayUrl: "", persist: false) == true)

        SafetyFilter.shared.install(SafetyFilterSnapshot(
            mutedWords: [], blockedPubkeys: [], mutedThreads: [],
            wotEnabled: true, qualifiedNetwork: [friend, stranger], userPubkey: me
        ))
        #expect(repo.ingest(strangerReceipt, relayUrl: "", persist: false) == true)
        #expect(row(repo, for: strangerReceipt) != nil)
    }

    /// `SafetyTests/purgeNonWotQualifiedScrubsInMemoryItems`.
    @Test func guard_purgeNonWotQualified_scrubsPublicRows_andKeepsPrivateOnes() {
        let me = hex(), myNote = hex(), alice = hex(), dmSender = hex()
        SafetyFilter.shared.install(SafetyFilterSnapshot(
            mutedWords: [], blockedPubkeys: [], mutedThreads: [],
            wotEnabled: true, qualifiedNetwork: [alice], userPubkey: me
        ))
        defer { SafetyFilter.shared.install(.empty) }
        let repo = repository(me: me, selfEventIds: [myNote])

        let aliceReply = event(kind: 1, pubkey: alice, tags: [["e", myNote, "", "reply"], ["p", me]])
        #expect(repo.ingest(aliceReply, relayUrl: "", persist: false) == true)
        let privateReply = event(kind: 1, pubkey: dmSender, tags: [["e", myNote, "", "reply"], ["p", me]])
        #expect(repo.ingest(privateReply, relayUrl: "", isPrivate: true, persist: false) == true)

        SafetyFilter.shared.install(SafetyFilterSnapshot(
            mutedWords: [], blockedPubkeys: [], mutedThreads: [],
            wotEnabled: true, qualifiedNetwork: [], userPubkey: me
        ))
        repo.purgeNonWotQualified()

        #expect(!repo.flatItems.contains { $0.actorPubkey == alice })
        #expect(repo.flatItems.contains { $0.actorPubkey == dmSender })
    }
}
