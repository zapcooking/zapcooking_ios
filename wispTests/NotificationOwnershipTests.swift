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
    private func zapReceipt(sender: String, tags: [[String]], bolt11: String? = nil,
                            message: String = "") -> NostrEvent {
        var all = tags + [
            ["description", #"{"pubkey":"\#(sender)","content":"\#(message)","tags":[]}"#]
        ]
        if let bolt11 { all.append(["bolt11", bolt11]) }
        return event(kind: 9735, pubkey: hex(), tags: all)
    }

    /// Decodes as 1,000 sats (`10u`); the body is filler `Bolt11.decode` accepts.
    private let invoice1000 = "lnbc10u1" + String(repeating: "q", count: 120)
    /// An invoice that states no amount.
    private let invoiceNoAmount = "lnbc1" + String(repeating: "q", count: 120)

    private func profileZapRow(_ repo: NotificationRepository, for receipt: NostrEvent) -> FlatNotificationItem? {
        repo.flatItems.first { $0.id == "profilezap:\(receipt.id)" }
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

    // MARK: - Finding 1: ownership by coordinate

    /// `30023:<my pubkey>:<d>` is mine by construction. The `e` beside it
    /// names a version of the recipe the app has not learned.
    @Test func reaction_onMyRecipeCoordinate_notifies() throws {
        SafetyFilter.shared.install(.empty)
        defer { SafetyFilter.shared.install(.empty) }
        let me = hex()
        let repo = repository(me: me)
        let reaction = event(kind: 7, pubkey: hex(), tags: [
            ["e", hex()], ["a", "30023:\(me):lemon-tart"], ["p", me], ["k", "30023"],
        ], content: "🍋")

        #expect(repo.ingest(reaction, relayUrl: "", persist: false) == true)
        let item = try #require(row(repo, for: reaction))
        #expect(item.kind == .reaction)
    }

    @Test func repost_ofMyRecipeCoordinate_notifies() throws {
        SafetyFilter.shared.install(.empty)
        defer { SafetyFilter.shared.install(.empty) }
        let me = hex()
        let repo = repository(me: me)
        let repost = event(kind: 6, pubkey: hex(), tags: [
            ["e", hex()], ["a", "30023:\(me):lemon-tart"], ["p", me], ["k", "30023"],
        ])

        #expect(repo.ingest(repost, relayUrl: "", persist: false) == true)
        let item = try #require(row(repo, for: repost))
        #expect(item.kind == .repost)
    }

    @Test func zap_onMyRecipeCoordinate_withAnUnknownEventId_notifies() throws {
        SafetyFilter.shared.install(.empty)
        defer { SafetyFilter.shared.install(.empty) }
        let me = hex()
        let repo = repository(me: me)
        let receipt = zapReceipt(sender: hex(), tags: [
            ["p", me], ["e", hex()], ["a", "30023:\(me):lemon-tart"],
        ])

        #expect(repo.ingest(receipt, relayUrl: "", persist: false) == true)
        let item = try #require(row(repo, for: receipt))
        #expect(item.kind == .zap)
    }

    /// Guard: a coordinate under someone else's pubkey is not mine, even
    /// when the event names me in a `p` tag and my pubkey appears in the
    /// coordinate's `d` part.
    @Test func engagement_onSomeoneElsesCoordinate_doesNotNotify() {
        SafetyFilter.shared.install(.empty)
        defer { SafetyFilter.shared.install(.empty) }
        let me = hex(), other = hex()
        let repo = repository(me: me)
        let theirs = "30023:\(other):lemon-tart"
        let lookalike = "30023:\(other):\(me)"

        for coordinate in [theirs, lookalike] {
            let reaction = event(kind: 7, pubkey: hex(),
                                 tags: [["e", hex()], ["a", coordinate], ["p", me]], content: "+")
            let repost = event(kind: 6, pubkey: hex(),
                               tags: [["e", hex()], ["a", coordinate], ["p", me]])
            let receipt = zapReceipt(sender: hex(),
                                     tags: [["p", me], ["e", hex()], ["a", coordinate]])
            for e in [reaction, repost, receipt] {
                #expect(repo.ingest(e, relayUrl: "", persist: false) == false, "kind \(e.kind) on \(coordinate)")
                #expect(row(repo, for: e) == nil, "kind \(e.kind) on \(coordinate)")
            }
        }
    }

    /// Guard: my own reaction to my own recipe is still not a notification.
    @Test func myOwnReaction_onMyRecipeCoordinate_doesNotNotify() {
        SafetyFilter.shared.install(.empty)
        defer { SafetyFilter.shared.install(.empty) }
        let me = hex()
        let repo = repository(me: me)
        let reaction = event(kind: 7, pubkey: me,
                             tags: [["e", hex()], ["a", "30023:\(me):lemon-tart"], ["p", me]], content: "+")
        #expect(repo.ingest(reaction, relayUrl: "", persist: false) == false)
        #expect(row(repo, for: reaction) == nil)
    }

    // MARK: - Finding 1: learning my own publishes

    /// A recipe, picture or video post published in this app is mine from
    /// the moment it is published. iOS reacts by `e` tag only, so the id has
    /// to be learned for the reaction to classify.
    @Test(arguments: [30023, 20, 21, 22, 34235, 34236])
    func reaction_onAPostOfThisKindIJustPublished_notifies(kind: Int) throws {
        SafetyFilter.shared.install(.empty)
        defer { SafetyFilter.shared.install(.empty) }
        let me = hex()
        let repo = repository(me: me)
        let mine = event(kind: kind, pubkey: me, tags: [["d", "lemon-tart"]])
        NotificationCenter.default.post(name: .nostrEventPublished, object: nil, userInfo: ["event": mine])

        let reaction = event(kind: 7, pubkey: hex(),
                             tags: [["e", mine.id], ["p", me], ["k", String(kind)]], content: "+")
        #expect(repo.ingest(reaction, relayUrl: "", persist: false) == true)
        let item = try #require(row(repo, for: reaction))
        #expect(item.referencedEventId == mine.id)
    }

    /// Guard: the publish hook already works for a note. Passes on main, and
    /// proves the hook reaches a repository built by these tests.
    @Test func reaction_onANoteIJustPublished_alreadyNotifies() throws {
        SafetyFilter.shared.install(.empty)
        defer { SafetyFilter.shared.install(.empty) }
        let me = hex()
        let repo = repository(me: me)
        let mine = event(kind: 1, pubkey: me, tags: [])
        NotificationCenter.default.post(name: .nostrEventPublished, object: nil, userInfo: ["event": mine])

        let reaction = event(kind: 7, pubkey: hex(), tags: [["e", mine.id], ["p", me]], content: "+")
        #expect(repo.ingest(reaction, relayUrl: "", persist: false) == true)
        _ = try #require(row(repo, for: reaction))
    }

    // MARK: - Finding 4: zaps without an e tag

    /// A receipt that names my recipe only by coordinate.
    @Test func zap_carryingOnlyMyCoordinate_notifies() throws {
        SafetyFilter.shared.install(.empty)
        defer { SafetyFilter.shared.install(.empty) }
        let me = hex(), sender = hex()
        let repo = repository(me: me)
        let receipt = zapReceipt(sender: sender, tags: [["p", me], ["a", "30023:\(me):lemon-tart"]])

        #expect(repo.ingest(receipt, relayUrl: "", persist: false) == true)
        let item = try #require(row(repo, for: receipt))
        #expect(item.kind == .zap)
        #expect(item.actorPubkey == sender)
    }

    /// Guard: a receipt for someone else is not mine, with or without an
    /// event tag.
    @Test func zap_forSomeoneElse_doesNotNotify() {
        SafetyFilter.shared.install(.empty)
        defer { SafetyFilter.shared.install(.empty) }
        let me = hex(), other = hex(), note = hex()
        let repo = repository(me: me, selfEventIds: [note])
        let profile = zapReceipt(sender: hex(), tags: [["p", other]])
        let onMyNoteButPaidToThem = zapReceipt(sender: hex(), tags: [["p", other], ["e", note]])
        for receipt in [profile, onMyNoteButPaidToThem] {
            #expect(repo.ingest(receipt, relayUrl: "", persist: false) == false)
            #expect(row(repo, for: receipt) == nil)
        }
    }

    // MARK: - Finding 1: the coordinate is kept on the row

    @Test func engagementOnMyCoordinate_keepsTheCoordinateOnTheRow() throws {
        SafetyFilter.shared.install(.empty)
        defer { SafetyFilter.shared.install(.empty) }
        let me = hex(), version = hex()
        let coordinate = "30023:\(me):lemon-tart"
        let repo = repository(me: me)

        let reaction = event(kind: 7, pubkey: hex(),
                             tags: [["e", version], ["a", coordinate], ["p", me]], content: "+")
        #expect(repo.ingest(reaction, relayUrl: "", persist: false) == true)
        let withId = try #require(row(repo, for: reaction))
        #expect(withId.referencedEventId == version)
        #expect(withId.referencedCoordinate == coordinate)

        // Named by coordinate only: the row is there at once, with no event
        // id; the coordinate is what it opens.
        let receipt = zapReceipt(sender: hex(), tags: [["p", me], ["a", coordinate]])
        #expect(repo.ingest(receipt, relayUrl: "", persist: false) == true)
        let coordinateOnly = try #require(row(repo, for: receipt))
        #expect(coordinateOnly.referencedEventId.isEmpty)
        #expect(coordinateOnly.referencedCoordinate == coordinate)
    }

    @Test func coordinateOwnership_readsOnlyAWellFormedCoordinateUnderMyPubkey() {
        let me = hex(), other = hex()
        func owned(_ value: String) -> String? {
            NotificationOwnership.coordinate(ownedBy: me, in: [["e", hex()], ["a", value]])
        }
        #expect(owned("30023:\(me):lemon-tart") == "30023:\(me):lemon-tart")
        #expect(owned("30023:\(me):a:d:with:colons") == "30023:\(me):a:d:with:colons")
        #expect(owned("30023:\(me):") == "30023:\(me):", "an empty d is still a coordinate")
        #expect(owned("30023:\(other):lemon-tart") == nil)
        #expect(owned("30023:\(other):\(me)") == nil)
        #expect(owned("\(me):30023:lemon-tart") == nil)
        #expect(owned("recipe:\(me):lemon-tart") == nil)
        #expect(owned("30023:\(me)") == nil)
        #expect(owned(me) == nil)
        #expect(NotificationOwnership.coordinate(ownedBy: "", in: [["a", "30023::x"]]) == nil)
    }

    // MARK: - The author slot on a reaction's e tag (sent by this app since #261)

    /// `["e", id, relay, author]`: the reactor names the target's author.
    /// When that is me, and the event p-tags me, the reaction is on my event
    /// even though the id is not one the app has learned.
    @Test func reaction_whoseETagNamesMeAsTheAuthor_notifies() throws {
        SafetyFilter.shared.install(.empty)
        defer { SafetyFilter.shared.install(.empty) }
        let me = hex(), recipeVersion = hex()
        let repo = repository(me: me)
        let reaction = event(kind: 7, pubkey: hex(), tags: [
            ["e", recipeVersion, "", me], ["p", me], ["k", "30023"],
        ], content: "+")

        #expect(repo.ingest(reaction, relayUrl: "", persist: false) == true)
        let item = try #require(row(repo, for: reaction))
        #expect(item.kind == .reaction)
        #expect(item.referencedEventId == recipeVersion)
    }

    /// Guards: an author slot naming someone else, an author slot naming me
    /// on an event that does not p-tag me, and a zap receipt (whose `e` tag
    /// carries no author) are not accepted on that signal.
    @Test func authorSlot_isNotEnoughWithoutTheRestOfTheSignal() {
        SafetyFilter.shared.install(.empty)
        defer { SafetyFilter.shared.install(.empty) }
        let me = hex(), other = hex()
        let repo = repository(me: me)
        let namesSomeoneElse = event(kind: 7, pubkey: hex(),
                                     tags: [["e", hex(), "", other], ["p", me]], content: "+")
        let doesNotTagMe = event(kind: 7, pubkey: hex(),
                                 tags: [["e", hex(), "", me], ["p", other]], content: "+")
        let receipt = zapReceipt(sender: hex(), tags: [["p", other], ["e", hex(), "", me]])
        for e in [namesSomeoneElse, doesNotTagMe, receipt] {
            #expect(repo.ingest(e, relayUrl: "", persist: false) == false, "kind \(e.kind)")
            #expect(row(repo, for: e) == nil)
        }
    }

    // MARK: - Finding 2: the self-id set keeps the most recent, and never resets

    @Test func mergeSelfEventIds_keepsWhatWasKnown_whenTheFetchIsSmall() {
        let before = ["published-here": 500, "old-note": 100]
        let merged = NotificationOwnership.mergeSelfEventIds(
            before: before, fetched: ["new-note": 600], cap: 500
        )
        #expect(merged == ["published-here": 500, "old-note": 100, "new-note": 600])
    }

    /// The bug: past 200 ids the set was replaced by the fetch's top 100,
    /// dropping ids learned at publish time. Here 250 known ids meet a fetch
    /// of 100 older ones; every known id newer than the cut survives.
    @Test func mergeSelfEventIds_pastTheCap_keepsTheMostRecent_notTheFetch() {
        var before: [String: Int] = [:]
        for i in 0..<250 { before["known-\(i)"] = 10_000 + i }
        var fetched: [String: Int] = [:]
        for i in 0..<100 { fetched["fetched-\(i)"] = i }

        let merged = NotificationOwnership.mergeSelfEventIds(before: before, fetched: fetched, cap: 300)
        #expect(merged.count == 300)
        for i in 0..<250 { #expect(merged["known-\(i)"] == 10_000 + i) }
        // The 50 newest of the fetch fill the rest.
        for i in 50..<100 { #expect(merged["fetched-\(i)"] == i) }
        for i in 0..<50 { #expect(merged["fetched-\(i)"] == nil) }
    }

    @Test func mergeSelfEventIds_takesTheNewerTimestamp_andCutsTheSameWayEveryTime() {
        let merged = NotificationOwnership.mergeSelfEventIds(
            before: ["a": 0, "b": 7], fetched: ["a": 9, "b": 3], cap: 10
        )
        #expect(merged == ["a": 9, "b": 7])

        // Equal timestamps: the cut is by id, so it does not depend on
        // dictionary order.
        let tied = ["d": 5, "b": 5, "a": 5, "c": 5]
        for _ in 0..<20 {
            let cut = NotificationOwnership.mergeSelfEventIds(before: tied, fetched: [:], cap: 2)
            #expect(cut == ["a": 5, "b": 5])
        }
        #expect(NotificationOwnership.mergeSelfEventIds(before: tied, fetched: [:], cap: 0).isEmpty)
    }

    /// The bounded `#e` filters take the newest ids, not an arbitrary slice.
    @Test func recentSelfEventIds_areNewestFirst() {
        let me = hex()
        let repo = repository(me: me)
        var refs: [String: Int] = [:]
        for i in 0..<150 { refs["id-\(i)"] = i }
        repo.setSelfEvents(refs)
        let recent = repo.recentSelfEventIds(limit: 100)
        #expect(recent.count == 100)
        #expect(recent.first == "id-149")
        #expect(recent.last == "id-50")
        #expect(repo.selfEventIds.count == 150)
    }

    // MARK: - Background resolve of an unknown target

    /// Counts what the resolver asks for.
    @MainActor
    final class FakeTargetSource: NotificationTargetSource {
        var local: [String: NostrEvent] = [:]
        var remote: [String: NostrEvent] = [:]
        private(set) var localCalls: [[String]] = []
        private(set) var remoteCalls: [[String]] = []

        func localEvents(ids: [String]) async -> [NostrEvent] {
            localCalls.append(ids)
            return ids.compactMap { local[$0] }
        }

        func remoteEvents(ids: [String]) async -> [NostrEvent] {
            remoteCalls.append(ids)
            return ids.compactMap { remote[$0] }
        }
    }

    private func keypair() throws -> (priv: Data, pub: String) {
        let priv = Schnorr.randomPrivkey()
        return (priv, Hex.encode(try Schnorr.xonlyPubkey(privkey32: priv)))
    }

    private func signedNote(by key: (priv: Data, pub: String), kind: Int = 1) throws -> NostrEvent {
        try NostrEvent.sign(privkey32: key.priv, pubkey: key.pub, kind: kind,
                            createdAt: Int(Date().timeIntervalSince1970),
                            tags: [["nonce", hex()]], content: "mine")
    }

    private func resolving(
        _ repo: NotificationRepository, me: String, source: FakeTargetSource
    ) -> NotificationTargetResolver {
        var limits = NotificationTargetResolver.Limits()
        limits.debounce = .milliseconds(5)
        let resolver = NotificationTargetResolver(me: me, repository: repo, source: source, limits: limits)
        repo.targetResolver = resolver
        return resolver
    }

    /// A reaction that p-tags me on a note the app has not learned: false
    /// now, then the note is fetched, found to be mine, and the reaction
    /// comes back through `ingest`.
    @Test func unknownTarget_thatIsMine_isFetched_andTheReactionNotifies() async throws {
        SafetyFilter.shared.install(.empty)
        defer { SafetyFilter.shared.install(.empty) }
        let mine = try keypair()
        let note = try signedNote(by: mine)
        let source = FakeTargetSource()
        source.remote[note.id] = note
        let repo = repository(me: mine.pub)
        let resolver = resolving(repo, me: mine.pub, source: source)
        var fired = 0
        let reaction = event(kind: 7, pubkey: hex(), tags: [["e", note.id], ["p", mine.pub]], content: "+")
        repo.effectProbe = { if $0.id == reaction.id { fired += 1 } }
        defer { repo.effectProbe = nil }

        #expect(repo.ingest(reaction, relayUrl: "wss://r.example", persist: false) == false)
        #expect(row(repo, for: reaction) == nil, "nothing is shown until the target is known to be mine")
        await resolver.waitUntilIdle()

        let item = try #require(row(repo, for: reaction))
        #expect(item.kind == .reaction)
        #expect(item.referencedEventId == note.id)
        #expect(repo.selfEventIds.contains(note.id))
        #expect(fired == 1)
        #expect(source.remoteCalls == [[note.id]])
        // The hellthread reference check reads `eventCache`; my own note
        // must not have been put there by the lookup.
        #expect(repo.event(forId: note.id) == nil)

        // Delivered again: a duplicate, and no second lookup.
        #expect(repo.ingest(reaction, relayUrl: "", persist: false) == false)
        await resolver.waitUntilIdle()
        #expect(fired == 1)
        #expect(source.remoteCalls.count == 1)
    }

    /// A target already on disk costs no relay request.
    @Test func unknownTarget_foundOnDisk_sendsNoRelayRequest() async throws {
        SafetyFilter.shared.install(.empty)
        defer { SafetyFilter.shared.install(.empty) }
        let me = hex(), recipe = hex()
        let source = FakeTargetSource()
        source.local[recipe] = NostrEvent(id: recipe, pubkey: me, kind: 30023, createdAt: 100,
                                          tags: [["d", "lemon-tart"]], content: "", sig: "")
        let repo = repository(me: me)
        let resolver = resolving(repo, me: me, source: source)
        let receipt = zapReceipt(sender: hex(), tags: [["p", me], ["e", recipe]])

        #expect(repo.ingest(receipt, relayUrl: "", persist: false) == false)
        await resolver.waitUntilIdle()

        let item = try #require(row(repo, for: receipt))
        #expect(item.kind == .zap)
        #expect(source.remoteCalls.isEmpty)
        #expect(resolver.remoteRequestCount == 0)
    }

    /// A target that turns out to be someone else's is asked for once. The
    /// same reaction delivered again, and a second reaction on the same
    /// target, cost nothing.
    @Test func unknownTarget_thatIsNotMine_isFetchedOnceOnly() async throws {
        SafetyFilter.shared.install(.empty)
        defer { SafetyFilter.shared.install(.empty) }
        let me = hex()
        let theirs = try signedNote(by: try keypair())
        let source = FakeTargetSource()
        source.remote[theirs.id] = theirs
        let repo = repository(me: me)
        let resolver = resolving(repo, me: me, source: source)
        let first = event(kind: 7, pubkey: hex(), tags: [["e", theirs.id], ["p", me]], content: "+")
        let second = event(kind: 6, pubkey: hex(), tags: [["e", theirs.id], ["p", me]])

        for _ in 0..<3 {
            for e in [first, second] {
                #expect(repo.ingest(e, relayUrl: "", persist: false) == false)
            }
            await resolver.waitUntilIdle()
        }
        #expect(source.remoteCalls == [[theirs.id]])
        #expect(source.localCalls.count == 1)
        #expect(row(repo, for: first) == nil)
        #expect(row(repo, for: second) == nil)
        #expect(!repo.selfEventIds.contains(theirs.id))
    }

    /// 120 reactions on 120 different unknown targets cost three requests of
    /// at most 50 ids, and delivering all of them again costs none.
    @Test func backlogOfUnknownTargets_costsABoundedNumberOfRequests() async {
        SafetyFilter.shared.install(.empty)
        defer { SafetyFilter.shared.install(.empty) }
        let me = hex()
        let source = FakeTargetSource()
        let repo = repository(me: me)
        let resolver = resolving(repo, me: me, source: source)
        let reactions = (0..<120).map { _ in
            event(kind: 7, pubkey: hex(), tags: [["e", hex()], ["p", me]], content: "+")
        }

        for e in reactions { _ = repo.ingest(e, relayUrl: "", persist: false) }
        await resolver.waitUntilIdle()
        #expect(source.remoteCalls.count == 3)
        #expect(source.remoteCalls.allSatisfy { $0.count <= 50 })
        #expect(Set(source.remoteCalls.flatMap { $0 }).count == 120)

        for e in reactions { _ = repo.ingest(e, relayUrl: "", persist: false) }
        await resolver.waitUntilIdle()
        #expect(source.remoteCalls.count == 3, "targets no relay returned are left alone for a while")
        #expect(resolver.remoteRequestCount == 3)
    }

    /// Many events on one unknown target are one id in one request.
    @Test func manyEventsOnOneUnknownTarget_areOneRequest() async throws {
        SafetyFilter.shared.install(.empty)
        defer { SafetyFilter.shared.install(.empty) }
        let mine = try keypair()
        let note = try signedNote(by: mine)
        let source = FakeTargetSource()
        source.remote[note.id] = note
        let repo = repository(me: mine.pub)
        let resolver = resolving(repo, me: mine.pub, source: source)
        let reactions = (0..<10).map { _ in
            event(kind: 7, pubkey: hex(), tags: [["e", note.id], ["p", mine.pub]], content: "+")
        }

        for e in reactions { _ = repo.ingest(e, relayUrl: "", persist: false) }
        await resolver.waitUntilIdle()
        #expect(source.remoteCalls == [[note.id]])
        for e in reactions { #expect(row(repo, for: e) != nil) }
    }

    /// A relay's answer is only believed when the event is signed by its
    /// author: an unsigned event carrying my pubkey does not make the target
    /// mine.
    @Test func unknownTarget_claimedForMeByAnUnsignedEvent_isNotMine() async {
        SafetyFilter.shared.install(.empty)
        defer { SafetyFilter.shared.install(.empty) }
        let me = hex(), forged = hex()
        let source = FakeTargetSource()
        source.remote[forged] = NostrEvent(id: forged, pubkey: me, kind: 1, createdAt: 100,
                                           tags: [], content: "", sig: "")
        let repo = repository(me: me)
        let resolver = resolving(repo, me: me, source: source)
        let reaction = event(kind: 7, pubkey: hex(), tags: [["e", forged], ["p", me]], content: "+")

        _ = repo.ingest(reaction, relayUrl: "", persist: false)
        await resolver.waitUntilIdle()
        #expect(row(repo, for: reaction) == nil)
        #expect(!repo.selfEventIds.contains(forged))
    }

    /// The re-ingest is an ordinary delivery: an actor blocked while the
    /// lookup was running is dropped by the same gate as any other.
    @Test func resolvedEngagement_stillPassesThroughTheGates() async throws {
        let mine = try keypair()
        let note = try signedNote(by: mine)
        let source = FakeTargetSource()
        source.remote[note.id] = note
        let repo = repository(me: mine.pub)
        let resolver = resolving(repo, me: mine.pub, source: source)
        SafetyFilter.shared.install(.empty)
        defer { SafetyFilter.shared.install(.empty) }
        let blockedActor = hex(), friend = hex()
        let fromBlocked = event(kind: 7, pubkey: blockedActor, tags: [["e", note.id], ["p", mine.pub]], content: "+")
        let fromFriend = event(kind: 7, pubkey: friend, tags: [["e", note.id], ["p", mine.pub]], content: "+")

        _ = repo.ingest(fromBlocked, relayUrl: "", persist: false)
        _ = repo.ingest(fromFriend, relayUrl: "", persist: false)
        SafetyFilter.shared.install(blockedSnapshot([blockedActor]))
        await resolver.waitUntilIdle()

        #expect(row(repo, for: fromBlocked) == nil)
        #expect(row(repo, for: fromFriend) != nil)
    }

    /// Guard: nothing is looked up for an event that does not name me, for
    /// my own action, or for a target already known.
    @Test func eventsThatCannotBeMine_areNeverLookedUp() async {
        SafetyFilter.shared.install(.empty)
        defer { SafetyFilter.shared.install(.empty) }
        let me = hex(), known = hex()
        let source = FakeTargetSource()
        let repo = repository(me: me, selfEventIds: [known])
        let resolver = resolving(repo, me: me, source: source)

        _ = repo.ingest(event(kind: 7, pubkey: hex(), tags: [["e", hex()], ["p", hex()]], content: "+"),
                        relayUrl: "", persist: false)
        _ = repo.ingest(event(kind: 7, pubkey: me, tags: [["e", hex()], ["p", me]], content: "+"),
                        relayUrl: "", persist: false)
        _ = repo.ingest(event(kind: 7, pubkey: hex(), tags: [["e", known], ["p", me]], content: "+"),
                        relayUrl: "", persist: false)
        _ = repo.ingest(event(kind: 1, pubkey: hex(), tags: [["e", hex(), "", "reply"], ["p", me]]),
                        relayUrl: "", persist: false)
        await resolver.waitUntilIdle()
        #expect(source.localCalls.isEmpty)
        #expect(source.remoteCalls.isEmpty)
    }

    // MARK: - Finding 6: kind-16 generic reposts (PR E)

    /// A repost of my picture is a kind 16, not a kind 6. It gets the same
    /// row a note repost gets.
    @Test func genericRepost_ofMyEvent_notifies() throws {
        SafetyFilter.shared.install(.empty)
        defer { SafetyFilter.shared.install(.empty) }
        let me = hex(), picture = hex()
        let repo = repository(me: me, selfEventIds: [picture])
        let repost = event(kind: 16, pubkey: hex(), tags: [["e", picture], ["p", me], ["k", "20"]])
        var fired = 0
        repo.effectProbe = { if $0.id == repost.id { fired += 1 } }
        defer { repo.effectProbe = nil }

        #expect(repo.ingest(repost, relayUrl: "", persist: false) == true)
        let item = try #require(row(repo, for: repost))
        #expect(item.kind == .repost)
        #expect(item.referencedEventId == picture)
        #expect(repo.summary.repostCount == 1)

        #expect(repo.ingest(repost, relayUrl: "", persist: false) == false, "delivered twice, shown once")
        #expect(repo.flatItems.filter { $0.id == repost.id }.count == 1)
        #expect(fired == 1)
    }

    /// A recipe is addressable: its repost may name the coordinate and an id
    /// the app has never seen, or no id at all. The coordinate under my
    /// pubkey is enough, and stays on the row.
    @Test func genericRepost_ofMyRecipeCoordinate_notifies_andKeepsTheCoordinate() throws {
        SafetyFilter.shared.install(.empty)
        defer { SafetyFilter.shared.install(.empty) }
        let me = hex()
        let repo = repository(me: me)
        let coordinate = "30023:\(me):pasta"
        let withId = event(kind: 16, pubkey: hex(),
                           tags: [["e", hex()], ["a", coordinate], ["p", me], ["k", "30023"]])
        let coordinateOnly = event(kind: 16, pubkey: hex(),
                                   tags: [["a", coordinate], ["p", me], ["k", "30023"]])

        #expect(repo.ingest(withId, relayUrl: "", persist: false) == true)
        #expect(repo.ingest(coordinateOnly, relayUrl: "", persist: false) == true)
        #expect(try #require(row(repo, for: withId)).referencedCoordinate == coordinate)
        let bare = try #require(row(repo, for: coordinateOnly))
        #expect(bare.kind == .repost)
        #expect(bare.referencedEventId.isEmpty)
        #expect(bare.referencedCoordinate == coordinate)
    }

    /// Guard: a generic repost of someone else's event that only mentions me.
    @Test func genericRepost_ofSomeoneElsesEvent_doesNotNotify() {
        SafetyFilter.shared.install(.empty)
        defer { SafetyFilter.shared.install(.empty) }
        let me = hex(), mine = hex(), other = hex()
        let repo = repository(me: me, selfEventIds: [mine])
        let byId = event(kind: 16, pubkey: hex(), tags: [["e", hex()], ["p", other], ["p", me], ["k", "20"]])
        let byCoordinate = event(kind: 16, pubkey: hex(),
                                 tags: [["a", "30023:\(other):pasta"], ["p", me], ["k", "30023"]])
        for repost in [byId, byCoordinate] {
            #expect(repo.ingest(repost, relayUrl: "", persist: false) == false)
            #expect(row(repo, for: repost) == nil)
        }
    }

    /// Guards: my own generic repost does not ping me, and a blocked
    /// reposter is dropped like a blocked kind-6 reposter.
    @Test func genericRepost_byMe_orByABlockedAuthor_doesNotNotify() {
        let me = hex(), picture = hex(), blocked = hex()
        SafetyFilter.shared.install(blockedSnapshot([blocked]))
        defer { SafetyFilter.shared.install(.empty) }
        let repo = repository(me: me, selfEventIds: [picture])
        let own = event(kind: 16, pubkey: me, tags: [["e", picture], ["p", me], ["k", "20"]])
        let fromBlocked = event(kind: 16, pubkey: blocked, tags: [["e", picture], ["p", me], ["k", "20"]])
        for repost in [own, fromBlocked] {
            #expect(repo.ingest(repost, relayUrl: "", persist: false) == false)
            #expect(row(repo, for: repost) == nil)
        }
    }

    /// A generic repost of a picture the app has not learned goes to the
    /// resolver like a kind 6 does: the picture is fetched, found to be
    /// mine, and the repost comes back through `ingest`.
    @Test func genericRepost_ofAnUnknownTargetThatIsMine_isResolved_andNotifies() async throws {
        SafetyFilter.shared.install(.empty)
        defer { SafetyFilter.shared.install(.empty) }
        let mine = try keypair()
        let picture = try signedNote(by: mine, kind: 20)
        let source = FakeTargetSource()
        source.remote[picture.id] = picture
        let repo = repository(me: mine.pub)
        let resolver = resolving(repo, me: mine.pub, source: source)
        let repost = event(kind: 16, pubkey: hex(), tags: [["e", picture.id], ["p", mine.pub], ["k", "20"]])

        #expect(repo.ingest(repost, relayUrl: "wss://r.example", persist: false) == false)
        #expect(row(repo, for: repost) == nil)
        await resolver.waitUntilIdle()

        let item = try #require(row(repo, for: repost))
        #expect(item.kind == .repost)
        #expect(item.referencedEventId == picture.id)
        #expect(source.remoteCalls == [[picture.id]])
    }

    /// The subscription and the backfill ask relays for kind 16 alongside
    /// kind 6. A kind that is classified but never requested never arrives.
    @Test func notificationFilters_askForBothRepostKinds() {
        #expect(NotificationOwnership.repostKinds == [6, 16])
        #expect(Set(NotificationOwnership.pTaggedKinds) == [1, Nip22.kindComment, 6, 16, 7, 9735])
    }

    /// A generic repost is written to disk and comes back from the
    /// notification query on the next launch. Before this it was outside
    /// `persistedKinds`, so the row would have lasted one session.
    @Test func genericRepost_onDisk_isLoadedAsANotification() async throws {
        let me = hex(), picture = hex(), reposter = hex()
        let repost = event(kind: 16, pubkey: reposter, tags: [["e", picture], ["p", me], ["k", "20"]])
        await EventStore.shared.persist([repost])
        let loaded = await EventStore.shared.loadNotifications(pubkey: me, selfEventIds: [picture], limit: 500)
        _ = await EventStore.shared.removeByAuthor(reposter)
        #expect(loaded.contains { $0.id == repost.id })
    }

    // MARK: - Finding 7: poll votes reloaded from disk

    /// A vote on my poll that is on disk comes back on the next launch.
    /// Votes need not name me in a `p` tag; the poll id is the only link.
    @Test func pollVote_onDisk_isLoadedByPollId() async throws {
        let poll = hex(), otherPoll = hex(), voter = hex()
        let vote = event(kind: Nip88.kindPollResponse, pubkey: voter,
                         tags: [["e", poll], ["response", "opt1"]])
        let elsewhere = event(kind: Nip88.kindPollResponse, pubkey: voter,
                              tags: [["e", otherPoll], ["response", "opt1"]])
        await EventStore.shared.persist([vote, elsewhere])
        let stored = await EventStore.shared.eventsByIds([vote.id, elsewhere.id])
        _ = try #require(stored.first { $0.id == vote.id }, "premise: the vote is on disk")

        let loaded = await EventStore.shared.loadPollVotes(pollIds: [poll], limit: 500)
        let none = await EventStore.shared.loadPollVotes(pollIds: [], limit: 500)
        _ = await EventStore.shared.removeByAuthor(voter)
        #expect(loaded.contains { $0.id == vote.id })
        #expect(!loaded.contains { $0.id == elsewhere.id }, "a vote on someone else's poll is not mine")
        #expect(none.isEmpty)
    }

    // MARK: - Profile zaps (PR D)

    /// A profile zap: the receipt names me and no event at all. Android's
    /// row: id `profilezap:<receipt id>`, the zapper as actor, the amount.
    @Test func profileZap_notifies_inAndroidsShape() throws {
        SafetyFilter.shared.install(.empty)
        defer { SafetyFilter.shared.install(.empty) }
        let me = hex(), sender = hex()
        let repo = repository(me: me)
        let receipt = zapReceipt(sender: sender, tags: [["p", me]], bolt11: invoice1000, message: "great recipes")

        #expect(repo.ingest(receipt, relayUrl: "", persist: false) == true)
        let item = try #require(profileZapRow(repo, for: receipt))
        #expect(item.kind == .zap)
        #expect(item.isProfileZap)
        #expect(item.actorPubkey == sender)
        #expect(item.zapSats == 1000)
        #expect(item.zapMessage == "great recipes")
        #expect(item.referencedEventId.isEmpty)
        #expect(item.referencedCoordinate == nil)
        #expect(row(repo, for: receipt) == nil, "the row is keyed profilezap:<id>, not by the bare receipt id")
        #expect(repo.summary.zapCount == 1)
        #expect(repo.summary.zapSats == 1000)
    }

    /// Android requires an amount above zero and a readable zapper.
    @Test func profileZap_withoutAnAmountOrAReadableSender_doesNotNotify() {
        SafetyFilter.shared.install(.empty)
        defer { SafetyFilter.shared.install(.empty) }
        let me = hex()
        let repo = repository(me: me)
        let noInvoice = zapReceipt(sender: hex(), tags: [["p", me]])
        let noAmount = zapReceipt(sender: hex(), tags: [["p", me]], bolt11: invoiceNoAmount)
        let junkInvoice = zapReceipt(sender: hex(), tags: [["p", me]], bolt11: "not-an-invoice")
        let noRequest = event(kind: 9735, pubkey: hex(), tags: [["p", me], ["bolt11", invoice1000]])
        let unreadableRequest = event(kind: 9735, pubkey: hex(),
                                      tags: [["p", me], ["bolt11", invoice1000], ["description", "not json"]])
        for receipt in [noInvoice, noAmount, junkInvoice, noRequest, unreadableRequest] {
            #expect(repo.ingest(receipt, relayUrl: "", persist: false) == false)
            #expect(profileZapRow(repo, for: receipt) == nil)
            #expect(row(repo, for: receipt) == nil)
        }
    }

    /// Guard: a receipt for someone else's profile, and my own zap to
    /// myself, are not notifications.
    @Test func profileZap_forSomeoneElse_orFromMyself_doesNotNotify() {
        SafetyFilter.shared.install(.empty)
        defer { SafetyFilter.shared.install(.empty) }
        let me = hex()
        let repo = repository(me: me)
        let theirs = zapReceipt(sender: hex(), tags: [["p", hex()]], bolt11: invoice1000)
        let fromMe = zapReceipt(sender: me, tags: [["p", me]], bolt11: invoice1000)
        for receipt in [theirs, fromMe] {
            #expect(repo.ingest(receipt, relayUrl: "", persist: false) == false)
            #expect(profileZapRow(repo, for: receipt) == nil)
        }
    }

    /// Guard: a receipt with an `e` tag is a zap on an event. When that
    /// event is not mine it stays dropped; it is never shown as a profile zap.
    @Test func zap_onAnEventThatIsNotMine_isNotAProfileZap() {
        SafetyFilter.shared.install(.empty)
        defer { SafetyFilter.shared.install(.empty) }
        let me = hex()
        let repo = repository(me: me)
        let receipt = zapReceipt(sender: hex(), tags: [["p", me], ["e", hex()]], bolt11: invoice1000)
        #expect(repo.ingest(receipt, relayUrl: "", persist: false) == false)
        #expect(profileZapRow(repo, for: receipt) == nil)
        #expect(row(repo, for: receipt) == nil)
    }

    /// Guard: a zap on my own note or my own coordinate keeps its ordinary
    /// row, with or without an amount.
    @Test func zap_onMyNoteOrCoordinate_isNotAProfileZap() throws {
        SafetyFilter.shared.install(.empty)
        defer { SafetyFilter.shared.install(.empty) }
        let me = hex(), note = hex()
        let repo = repository(me: me, selfEventIds: [note])
        let onNote = zapReceipt(sender: hex(), tags: [["p", me], ["e", note]], bolt11: invoice1000)
        let onCoordinate = zapReceipt(sender: hex(), tags: [["p", me], ["a", "30023:\(me):lemon-tart"]])
        for receipt in [onNote, onCoordinate] {
            #expect(repo.ingest(receipt, relayUrl: "", persist: false) == true)
            let item = try #require(row(repo, for: receipt))
            #expect(!item.isProfileZap)
            #expect(profileZapRow(repo, for: receipt) == nil)
        }
    }

    /// As on Android, a receipt paid to me whose only target is someone
    /// else's coordinate (a stream hosted under a service's key) is shown as
    /// a profile zap rather than hidden.
    @Test func zap_paidToMe_onSomeoneElsesCoordinateOnly_showsAsAProfileZap() throws {
        SafetyFilter.shared.install(.empty)
        defer { SafetyFilter.shared.install(.empty) }
        let me = hex(), sender = hex()
        let repo = repository(me: me)
        let receipt = zapReceipt(sender: sender, tags: [["p", me], ["a", "30311:\(hex()):stream"]],
                                 bolt11: invoice1000)
        #expect(repo.ingest(receipt, relayUrl: "", persist: false) == true)
        let item = try #require(profileZapRow(repo, for: receipt))
        #expect(item.isProfileZap)
        #expect(item.actorPubkey == sender)
    }

    /// The same gates as any zap: a sender outside the web of trust is
    /// dropped and takes no seen slot; a blocked sender is dropped; and a
    /// profile zap delivered twice notifies and fires once.
    @Test func profileZap_passesTheSameGates_andDedupes() throws {
        let me = hex(), friend = hex(), stranger = hex(), blocked = hex()
        let repo = repository(me: me)
        var fired = 0
        repo.effectProbe = { if $0.isProfileZap { fired += 1 } }
        defer { repo.effectProbe = nil }
        func snapshot(network: Set<String>) -> SafetyFilterSnapshot {
            SafetyFilterSnapshot(mutedWords: [], blockedPubkeys: [blocked], mutedThreads: [],
                                 wotEnabled: true, qualifiedNetwork: network, userPubkey: me)
        }
        SafetyFilter.shared.install(snapshot(network: [friend, blocked]))
        defer { SafetyFilter.shared.install(.empty) }

        let fromStranger = zapReceipt(sender: stranger, tags: [["p", me]], bolt11: invoice1000)
        let fromBlocked = zapReceipt(sender: blocked, tags: [["p", me]], bolt11: invoice1000)
        let fromFriend = zapReceipt(sender: friend, tags: [["p", me]], bolt11: invoice1000)
        #expect(repo.ingest(fromStranger, relayUrl: "", persist: false) == false)
        #expect(repo.ingest(fromBlocked, relayUrl: "", persist: false) == false)
        #expect(repo.ingest(fromFriend, relayUrl: "", persist: false) == true)
        #expect(repo.ingest(fromFriend, relayUrl: "", persist: false) == false)
        #expect(repo.flatItems.filter { $0.id == "profilezap:\(fromFriend.id)" }.count == 1)
        #expect(fired == 1)

        SafetyFilter.shared.install(snapshot(network: [friend, blocked, stranger]))
        #expect(repo.ingest(fromStranger, relayUrl: "", persist: false) == true, "a gate drop took no seen slot")
        _ = try #require(profileZapRow(repo, for: fromStranger))
        #expect(profileZapRow(repo, for: fromBlocked) == nil)
        #expect(fired == 2)
    }

    /// The row says what was zapped; an ordinary zap keeps its verb.
    @Test func profileZap_readsZappedYourProfile() {
        var profile = FlatNotificationItem(id: "profilezap:x", kind: .zap, actorPubkey: hex(),
                                           referencedEventId: "", timestamp: 1, zapSats: 21)
        profile.isProfileZap = true
        let ordinary = FlatNotificationItem(id: "y", kind: .zap, actorPubkey: hex(),
                                            referencedEventId: hex(), timestamp: 1, zapSats: 21)
        #expect(NotificationStyle.actionText(for: profile) == "zapped your profile")
        #expect(NotificationStyle.actionText(for: ordinary) == "zapped")
        for kind in NotificationKind.allCases {
            let item = FlatNotificationItem(id: "k", kind: kind, actorPubkey: "", referencedEventId: "", timestamp: 1)
            #expect(NotificationStyle.actionText(for: item) == NotificationStyle.actionText(kind))
        }
    }
}
