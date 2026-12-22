import Foundation
import Observation
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// In-memory store for inbound notification events. Mirrors Android's flat-row
/// model — every event is its own row, no grouping, no aggregation. LRU dedup,
/// timestamp-desc ordering, persistent only for last-read / latest-seen /
/// self-event-id state.
@MainActor
@Observable
final class NotificationRepository {
    static let shared = NotificationRepository()

    private(set) var flatItems: [FlatNotificationItem] = []
    private(set) var summary: NotificationSummary = NotificationSummary()
    /// targetEventId → optimistic kind-1 reply events the user has just sent.
    /// Rendered instantly under the expanded composer. Keyed by the event being
    /// replied to (the actor's reply/quote/mention event id).
    private(set) var inlineReplies: [String: [NostrEvent]] = [:]
    /// Cache of every inbound event we've ingested, keyed by id. Lets row views
    /// render the actor's note (kind 1/quote/mention) without a re-fetch.
    /// Capped by trimming alongside the seen-id LRU.
    private(set) var eventCache: [String: NostrEvent] = [:]

    func event(forId id: String) -> NostrEvent? { eventCache[id] }

    /// Cache a referenced poll event (kind 1068 / 6969) without creating a
    /// notification row. Lets a collapsed `.pollVote` / `.zap` row resolve its
    /// selected-option label(s) via `event(forId:)` — `classifyPollVote` only
    /// stores the chosen option *ids*, and the human-readable labels live in
    /// the poll's `option` / `poll_option` tags. Idempotent; never overwrites a
    /// fuller copy already present.
    func cacheReferencedEvent(_ event: NostrEvent) {
        guard event.kind == Nip88.kindPoll || event.kind == Nip69.kindZapPoll else { return }
        if eventCache[event.id] == nil { eventCache[event.id] = event }
    }

    /// Caller-supplied set of the user's most-recent own event ids. Drives reply/
    /// quote/repost/reaction reference-event ownership checks. NotificationsViewModel
    /// keeps this fresh.
    var selfEventIds: Set<String> = []

    /// `createdAt` for the ids in `selfEventIds`, where known. Lets the set
    /// be cut to its most recent entries and sliced newest-first. An id with
    /// no entry (set directly, or persisted by an older build) counts as 0.
    private(set) var selfEventCreatedAt: [String: Int] = [:]

    /// `selfEventIds` with their timestamps.
    var selfEventRefs: [String: Int] {
        var refs: [String: Int] = [:]
        refs.reserveCapacity(selfEventIds.count)
        for id in selfEventIds { refs[id] = selfEventCreatedAt[id] ?? 0 }
        return refs
    }

    /// Replace the own-event set wholesale (the result of a merge).
    func setSelfEvents(_ refs: [String: Int]) {
        selfEventIds = Set(refs.keys)
        selfEventCreatedAt = refs
        persistSelfEventIds()
    }

    /// Add one own event. `owner` is the account the caller learned it for;
    /// returns false, changing nothing, when that is no longer the bound
    /// account (a lookup that finished after an account switch).
    @discardableResult
    func learnSelfEvent(id: String, createdAt: Int, owner: String) -> Bool {
        guard !activePubkey.isEmpty, owner == activePubkey else { return false }
        let inserted = selfEventIds.insert(id).inserted
        let known = selfEventCreatedAt[id] ?? 0
        if createdAt > known { selfEventCreatedAt[id] = createdAt }
        if inserted || createdAt > known { persistSelfEventIds() }
        return true
    }

    /// The newest `limit` own event ids, newest first. The `#e` / `#q`
    /// subscription filters are bounded, so they take the ids most likely to
    /// be answered rather than an arbitrary slice of the set.
    func recentSelfEventIds(limit: Int) -> [String] {
        selfEventRefs
            .sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }
            .prefix(limit)
            .map(\.key)
    }

    /// Looks up engagement targets `ingest` could not place. Installed by
    /// `NotificationsViewModel`; nil in a repository nothing has started.
    var targetResolver: NotificationTargetResolver?

    private var seenEventIds: Set<String> = []
    private var seenOrder: [String] = []
    private static let seenCap = 2000
    private static let flatCap = 500

    private var activePubkey: String = ""
    /// Active user's raw 32-byte privkey, set by `NotificationsViewModel` after
    /// `bind(activePubkey:)`. Required for DIP-03 zap receipt decoding — the
    /// classifier attempts to decrypt the inner kind-9733 with this privkey
    /// and falls back to the public kind-9734 pubkey on failure. nil for
    /// remote-signer / watch-only accounts.
    private var activePrivkey32: Data? = nil

    func setActivePrivkey32(_ data: Data?) {
        activePrivkey32 = data
    }

    #if DEBUG
    /// Set by tests to observe which arrivals reach `fireEffects`. Carries
    /// the whole item so a test can filter to its own fixture — the
    /// repository is a singleton and suites run in parallel, so a bare kind
    /// picks up other suites' traffic.
    var effectProbe: ((FlatNotificationItem) -> Void)?
    #endif

    /// Wall-clock floor for firing notification sounds/haptics. Initialized to
    /// app-launch and bumped to `now` every time the app re-enters the
    /// foreground, so an overnight backlog of relay events doesn't blast
    /// hundreds of sounds when the user reopens the app. Only events whose
    /// `createdAt` is at or after this threshold are considered "live arrivals
    /// the user is here to witness."
    private var soundEligibleAfter: Int = Int(Date().timeIntervalSince1970)

    init() {
        #if canImport(UIKit)
        NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.soundEligibleAfter = Int(Date().timeIntervalSince1970)
            }
        }
        #endif
        // Track user-authored kind-1 / poll publishes in real time so a reply
        // landing seconds later classifies as `.reply` instead of falling
        // through to `.mention`. Without this hook, `selfEventIds` only learns
        // about new own-events when the 5-min `refreshSelfEventIds` cycle
        // queries relays — long enough that an early reply gets misclassified
        // and locked in by the `insertSeen` dedup.
        NotificationCenter.default.addObserver(
            forName: .nostrEventPublished,
            object: nil,
            queue: .main
        ) { [weak self] note in
            MainActor.assumeIsolated {
                self?.trackOwnPublish(note)
            }
        }
    }

    private func trackOwnPublish(_ note: Notification) {
        guard let event = note.userInfo?["event"] as? NostrEvent else { return }
        guard !activePubkey.isEmpty, event.pubkey == activePubkey else { return }
        // Notes, comments, polls, and everything else published as a post:
        // recipes, pictures, videos. A comment I just published is an own
        // event too: without it a reply to that comment misclassifies until
        // the next refresh.
        guard NotificationOwnership.ownKinds.contains(event.kind) else { return }
        learnSelfEvent(id: event.id, createdAt: event.createdAt, owner: activePubkey)
        // Cache the poll itself so a vote landing later this session can
        // resolve its selected-option label(s) in the collapsed row.
        cacheReferencedEvent(event)
    }

    func bind(activePubkey: String) {
        if activePubkey != self.activePubkey {
            self.activePubkey = activePubkey
            flatItems = []
            summary = NotificationSummary()
            inlineReplies = [:]
            eventCache = [:]
            seenEventIds = []
            seenOrder = []
            // Warm-load self event ids from prior launch so cold-start filters work even before
            // the first network call returns.
            let cached = UserDefaults.standard.stringArray(forKey: "notif_self_eventids_\(activePubkey)") ?? []
            selfEventIds = Set(cached)
            let stamps = UserDefaults.standard.dictionary(forKey: "notif_self_event_ts_\(activePubkey)") as? [String: Int] ?? [:]
            selfEventCreatedAt = stamps.filter { selfEventIds.contains($0.key) }
        }
    }

    // MARK: - Ingestion

    /// Returns true if the event produced a notification (was relevant + not duplicate).
    /// Pass `persist: false` when re-ingesting events that came *from* the local cache to
    /// avoid pointless write-back churn. Pass `isPrivate: true` when the event was
    /// materialized from an unwrapped gift wrap (private reply / reaction); the resulting
    /// `FlatNotificationItem.isPrivate` drives the lock icon in the row.
    @discardableResult
    func ingest(_ event: NostrEvent, relayUrl: String, isFromDmRelay: Bool = false, isPrivate: Bool = false, persist: Bool = true) -> Bool {
        guard !activePubkey.isEmpty else { return false }
        // Safety chokepoint. Every caller — live subs, 24h backfill, disk
        // hydration, future paths — funnels through ingest, so the full
        // SafetyFilter gate lives HERE rather than at each call site (the
        // backfill path once forgot its pre-filter and leaked unfiltered
        // events). A drop under today's rules takes no seen slot — if the
        // user later relaxes the filter, a re-delivered event can still
        // notify. Two carve-outs:
        // gift-wrap rumors (`isPrivate`) are e2e-private and WoT/word-exempt
        // by design, and kind-9735 receipts are signed by the LN service —
        // their real sender is judged post-classification below.
        if !isPrivate, event.kind != 9735,
           SafetyFilter.shared.shouldDrop(event: event, context: .notifications) {
            return false
        }
        // Already notified: nothing below can change the answer. This only
        // reads the seen set. An event takes its seen slot at the very end,
        // after it has classified and passed every gate, so one that is turned
        // away here and now (its target is not in `selfEventIds` yet, or a
        // gate dropped it under today's rules) can still notify when a relay
        // delivers it again. Marking it seen up front silenced it for the
        // rest of the session.
        if seenEventIds.contains(event.id) { return false }

        // Drop the user's own actions for non-zap kinds — your own reply/quote/repost/
        // reaction shouldn't ping you. Zaps are evaluated by the resolved zap-request
        // pubkey inside `classifyZap`, since the receipt's `pubkey` is the LN service.
        if event.kind != 9735 && event.pubkey == activePubkey { return false }

        var item: FlatNotificationItem?
        switch event.kind {
        case 1:    item = classifyKind1(event)
        case Nip22.kindComment: item = classifyComment(event)
        case 6, 16: item = classifyRepost(event)
        case 7:    item = classifyReaction(event)
        case 9735: item = classifyZap(event, isFromDmRelay: isFromDmRelay)
        case Nip88.kindPollResponse: item = classifyPollVote(event)
        default:   item = nil
        }

        if isPrivate { item?.isPrivate = true }

        guard let item else {
            requestTargetResolution(for: event, relayUrl: relayUrl, isFromDmRelay: isFromDmRelay,
                                    isPrivate: isPrivate, persist: persist)
            return false
        }
        // Hellthread reference suppression: reactions/zaps/reposts whose target
        // event is a hellthread pass the p-tag count check (they have few p-tags
        // themselves) but are still noise. If the referenced event is already in
        // cache, drop immediately; if not, the event was never ingested so the
        // notification is orphaned and will show nothing useful anyway.
        let hellSnap = SafetyFilter.shared.snapshot
        if hellSnap.hellthreadFilterEnabled,
           !item.referencedEventId.isEmpty,
           let referenced = eventCache[item.referencedEventId],
           referenced.isHellthread(threshold: hellSnap.hellthreadThreshold) { return false }
        // Self-zap (zapping your own note from your own wallet) — drop after
        // classification, since `actorPubkey` is the resolved zap-request signer.
        if item.kind == .zap && item.actorPubkey == activePubkey { return false }
        // Zap safety gate — the receipt's `pubkey` is the LN service, so the
        // generic chokepoint above deliberately skipped kind-9735. Judge the
        // resolved zap-request signer instead: blocked senders always drop;
        // non-WoT senders drop unless the zap is private/anonymous
        // (`isPrivateZap`, set by `classifyZap` — NOT the gift-wrap `isPrivate`
        // param, which is never true for zaps): an e2e-private zap reached the
        // user through the same trusted channel as a DM, and an anonymous one
        // has no judgeable sender.
        if item.kind == .zap {
            if SafetyFilter.shared.snapshot.blockedPubkeys.contains(item.actorPubkey) { return false }
            if !item.isPrivateZap, !SafetyFilter.shared.isWotQualified(item.actorPubkey) { return false }
        }
        // Sub-thread suppression: for a reply that answers someone *else's*
        // event nested under my content, drop it when that parent's author is
        // blocked — when non-blocked A answers blocked B's reply, B's own
        // event is never persisted, so the cached parent / e-tag author hint
        // is the only surviving signal. A reply that targets one of my own
        // events always notifies (zapcooking/zapcooking_ios#220): the p-tag
        // chain is built by carry-forward and names every thread
        // participant, so testing it chain-wide silently swallowed replies
        // to my own notes whenever any participant was muted. Muting scopes
        // to the actor — already judged at the chokepoint above — and muted
        // content is hidden at render time. Scope is `.reply` only: a
        // `.mention`/`.quote` targets your content directly and merely
        // incidentally p-tags a blocked user, so dropping those would hide
        // legitimate notifications. This is the single ingest chokepoint, so
        // it also covers the disk-seed hydration path.
        if item.kind == .reply, !item.replyTargetIsMine {
            let blocked = SafetyFilter.shared.snapshot.blockedPubkeys
            if !blocked.isEmpty,
               let parentAuthor = replyParentAuthor(of: item, source: event),
               blocked.contains(parentAuthor) {
                return false
            }
        }
        // Classified, and every gate passed: only now is the event seen.
        // Everything that fires a sound or a haptic is below this line, so a
        // re-delivered event reaches the effect path at most once.
        guard insertSeen(event.id) else { return false }
        eventCache[event.id] = event

        // Poll votes don't get a row each — they fold into one consolidated
        // per-poll row grouped by choice. This both matches how the poll
        // breakdown reads elsewhere and stops a heavily-voted poll from
        // pushing itself (and everything else) out of the capped flat buffer.
        if item.kind == .pollVote {
            let changed = mergePollVote(item)
            if changed, persist {
                Task { await EventPersistQueue.shared.enqueue(event) }
            }
            if changed {
                fireEffects(for: item, persist: persist)
            }
            return changed
        }
        // Insert in timestamp-desc sorted position so the FIFO eviction at the
        // tail actually drops the oldest item. A backfill burst delivers items
        // out of order — without this, old events get placed at index 0 and
        // push the most recent (in-window) items off the end of the buffer,
        // which silently zeroes out `computeSummary24h`'s last-24h counters.
        // Apply the array mutation in a non-animating transaction so any
        // ambient SwiftUI animation in scope (e.g. the audio-player slide on
        // the parent shell) can't catch a sorted insert and "float" a late-
        // arriving row down from its insertion index over existing rows.
        let insertIdx = flatItems.firstIndex(where: { $0.timestamp < item.timestamp }) ?? flatItems.count
        withTransaction(Transaction(animation: nil)) {
            flatItems.insert(item, at: insertIdx)
            if flatItems.count > Self.flatCap { flatItems.removeLast(flatItems.count - Self.flatCap) }
        }

        summary = computeSummary24h()
        bumpLatestTimestamp(item.timestamp)

        // Mirror to ObjectBox so the next launch can paint instantly from disk.
        // Fire-and-forget — the actor handles its own queue and `persist` is a
        // no-op for kinds outside the persistedKinds set.
        if persist {
            Task { await EventPersistQueue.shared.enqueue(event) }
        }
        fireEffects(for: item, persist: persist)
        return true
    }

    /// Sound, haptic and bottom-bar burst for a freshly arrived notification.
    /// The per-type rules live in `NotificationEffectPlan`, which documents
    /// and tests the Android parity table; this only supplies live state.
    private func fireEffects(for item: FlatNotificationItem, persist: Bool) {
        #if DEBUG
        // Test seam. The live gates below — foreground, `soundEligibleAfter`
        // — never hold in a test process, so without this there is no way to
        // assert that a path reaches the effects at all. That is the failure
        // this exists for: `.pollVote` and `.pollEnded` were in the effect
        // table but neither path called this, and the unit tests on the
        // table passed the whole time.
        effectProbe?(item)
        #endif
        guard persist else { return }
        guard item.timestamp >= soundEligibleAfter else { return }
        #if canImport(UIKit)
        let state = UIApplication.shared.applicationState
        guard state == .active else { return }
        #endif
        // DMs arrive through `DmRepository`, which fires their own effects.
        guard item.kind != .dm else { return }
        let enabled = NotificationFilterStore.loadActive()
        NotificationEffectPlan.plan(
            for: item.kind,
            soundsOn: AppSettings.shared.notificationSoundsEnabled,
            typeEnabled: enabled.contains(NotificationFilter.bucket(for: item.kind))
        ).fire()
    }

    /// Insert a synthetic `.pollEnded` row. Called by `NotificationsViewModel`'s
    /// poll-end scan once a poll's `endsAt` / `closed_at` is in the past and we
    /// haven't already surfaced it. Caller is responsible for dedup via
    /// `selfPollEndedNotified` so the row doesn't re-appear after relaunch.
    func insertPollEnded(pollEvent: NostrEvent, endedAt: Int) -> Bool {
        let syntheticId = "poll-ended:\(pollEvent.id)"
        guard insertSeen(syntheticId) else { return false }
        let item = FlatNotificationItem(
            id: syntheticId,
            kind: .pollEnded,
            actorPubkey: pollEvent.pubkey,
            referencedEventId: pollEvent.id,
            timestamp: endedAt
        )
        eventCache[pollEvent.id] = pollEvent
        let insertIdx = flatItems.firstIndex(where: { $0.timestamp < item.timestamp }) ?? flatItems.count
        flatItems.insert(item, at: insertIdx)
        if flatItems.count > Self.flatCap { flatItems.removeLast(flatItems.count - Self.flatCap) }
        summary = computeSummary24h()
        bumpLatestTimestamp(item.timestamp)
        // Live insertion of a synthetic row. Duplicates never reach here
        // (`insertSeen` above). The `soundEligibleAfter` floor drops polls
        // that ended before this session, matching live ingest.
        fireEffects(for: item, persist: true)
        return true
    }

    /// Fold a single kind-1018 vote into a per-poll consolidated row, keyed
    /// `poll-votes:<pollId>`. Latest-wins per voter so a re-vote updates the
    /// tally in place. Returns true when the row was created or its tally
    /// actually changed (older/duplicate votes are a no-op).
    private func mergePollVote(_ vote: FlatNotificationItem) -> Bool {
        let pollId = vote.referencedEventId
        let rowId = "poll-votes:\(pollId)"
        let record = PollVoteRecord(timestamp: vote.timestamp, optionIds: vote.voteOptionIds)

        if let idx = flatItems.firstIndex(where: { $0.id == rowId }) {
            var row = flatItems[idx]
            if let prev = row.pollVotes[vote.actorPubkey], vote.timestamp <= prev.timestamp {
                return false   // older or duplicate vote — ignore
            }
            row.pollVotes[vote.actorPubkey] = record
            // Surface the most-recent voter + their choice on the collapsed row
            // and float the row up to the newest vote's time.
            if vote.timestamp >= row.timestamp {
                row.actorPubkey = vote.actorPubkey
                row.voteOptionIds = vote.voteOptionIds
                row.timestamp = vote.timestamp
            }
            withTransaction(Transaction(animation: nil)) {
                flatItems.remove(at: idx)
                let insertIdx = flatItems.firstIndex(where: { $0.timestamp < row.timestamp }) ?? flatItems.count
                flatItems.insert(row, at: insertIdx)
            }
            summary = computeSummary24h()
            bumpLatestTimestamp(row.timestamp)
            return true
        }

        var row = FlatNotificationItem(
            id: rowId,
            kind: .pollVote,
            actorPubkey: vote.actorPubkey,
            referencedEventId: pollId,
            timestamp: vote.timestamp,
            voteOptionIds: vote.voteOptionIds
        )
        row.pollVotes = [vote.actorPubkey: record]
        withTransaction(Transaction(animation: nil)) {
            let insertIdx = flatItems.firstIndex(where: { $0.timestamp < row.timestamp }) ?? flatItems.count
            flatItems.insert(row, at: insertIdx)
            if flatItems.count > Self.flatCap { flatItems.removeLast(flatItems.count - Self.flatCap) }
        }
        summary = computeSummary24h()
        bumpLatestTimestamp(row.timestamp)
        return true
    }

    /// Seed a poll event into the cache so consolidated `.pollVote` rows can
    /// resolve choice labels even for polls that are still active (the
    /// poll-ended scan only caches polls that have closed).
    func cachePollEvent(_ event: NostrEvent) {
        guard event.kind == Nip88.kindPoll || event.kind == Nip69.kindZapPoll else { return }
        eventCache[event.id] = event
    }

    func addInlineReply(_ event: NostrEvent, targetEventId: String) {
        var current = inlineReplies[targetEventId] ?? []
        current.append(event)
        inlineReplies[targetEventId] = current
    }

    /// Replace the DM rows in `flatItems` with the latest snapshot from
    /// DmRepository. One FlatNotificationItem per conversation, kind == .dm.
    func upsertDms(_ items: [FlatNotificationItem]) {
        withTransaction(Transaction(animation: nil)) {
            flatItems.removeAll { $0.kind == .dm }
            for item in items {
                let i = flatItems.firstIndex(where: { $0.timestamp < item.timestamp }) ?? flatItems.count
                flatItems.insert(item, at: i)
            }
            if flatItems.count > Self.flatCap { flatItems.removeLast(flatItems.count - Self.flatCap) }
        }
        summary = computeSummary24h()
    }

    // MARK: - Classification

    /// Re-run `classifyKind1` over every in-memory `.mention` row and promote
    /// any whose source event actually targets one of the user's notes to
    /// `.reply` (or `.quote`). Called by `NotificationsViewModel` after
    /// `refreshSelfEventIds` discovers ids that weren't in the warm-load /
    /// publish-time set — without this, the row's icon stays frozen at "@"
    /// and the 24h summary counters undercount replies until cold relaunch.
    /// Promotion is one-way (mention → reply / quote); the set only grows
    /// within a refresh, so a row already classified as `.reply` can never
    /// legitimately reverse.
    func reclassifyKind1Mentions() {
        guard !flatItems.isEmpty else { return }
        var changed = false
        withTransaction(Transaction(animation: nil)) {
            for idx in flatItems.indices {
                let item = flatItems[idx]
                guard item.kind == .mention else { continue }
                guard let event = eventCache[item.id] else { continue }
                guard let replacement = classifyKind1(event), replacement.kind != .mention else { continue }
                var updated = replacement
                updated.isPrivate = item.isPrivate
                flatItems[idx] = updated
                changed = true
            }
        }
        if changed {
            summary = computeSummary24h()
        }
    }

    /// A NIP-22 comment aimed at me.
    ///
    /// Comments reach me three ways, in descending specificity:
    ///
    /// 1. the lowercase `e` names one of my events — someone answered that
    ///    event directly, and `k` says whether it was a note or a comment;
    /// 2. the uppercase `E` names one of my events — a comment somewhere
    ///    under my root, the mixed-thread case Sidecar captured where a
    ///    kind-1 thread continues in kind-1111;
    /// 3. neither, but the uppercase `P` names me — my root, quoted by id I
    ///    do not hold locally. Kept because the `P` tag is the author
    ///    attribution the spec requires, so it is the last honest signal that
    ///    this was aimed at me.
    ///
    /// Addressable scope (`A`/`a`, e.g. a comment on my kind-30023 recipe) is
    /// handled only through an event id. NIP-22 has the lowercase side carry
    /// an `e` next to the `a`, so a spec-shaped comment on my recipe reaches
    /// case 3 with that `e` as its target. A comment that names the recipe
    /// only by coordinate is dropped on purpose: a row opens its target by
    /// event id, and a coordinate has none until the recipe is fetched.
    ///
    /// All three land as `.reply`, not a new kind: a comment *is* a reply for
    /// filtering, counting and effects. Only `parentKind` differs, and only
    /// the caption reads it.
    private func classifyComment(_ event: NostrEvent) -> FlatNotificationItem? {
        let parentId = Nip22.parentEventId(of: event)
        let rootId = Nip22.rootEventId(of: event)
        let parentKind = Nip22.parentKind(of: event)

        let target: String?
        if let parentId, selfEventIds.contains(parentId) {
            target = parentId
        } else if let rootId, selfEventIds.contains(rootId) {
            // Under my root but answering someone else — show what they
            // actually replied to, as `classifyKind1` does.
            target = parentId ?? rootId
        } else if Nip22.rootAuthor(of: event) == activePubkey
                    || Nip22.parentAuthor(of: event) == activePubkey {
            target = parentId ?? rootId
        } else {
            return nil
        }
        // Nil only for a coordinate-only (`A`/`a`) comment — see above.
        guard let referenced = target else { return nil }

        let parentTag = event.tags.first { $0.first == "e" && $0.count >= 2 && $0[1] == referenced }
        let hint = (parentTag?.count ?? 0) >= 3 ? [parentTag![2]] : []
        return FlatNotificationItem(
            id: event.id,
            kind: .reply,
            actorPubkey: event.pubkey,
            referencedEventId: referenced,
            timestamp: event.createdAt,
            relayHints: hint,
            replyTargetIsMine: selfEventIds.contains(referenced),
            parentKind: parentKind
        )
    }

    private func classifyKind1(_ event: NostrEvent) -> FlatNotificationItem? {
        // Reply: any "e" tag pointing at one of my notes wins.
        if let selfETag = event.tags.first(where: { $0.first == "e" && $0.count >= 2 && selfEventIds.contains($0[1]) }) {
            // Show what the actor actually replied to — the immediate parent — which for a
            // reply-to-a-reply is someone else's note nested under mine, not my root post.
            let parentId = Nip10.replyTarget(of: event) ?? selfETag[1]
            let parentTag = event.tags.first { $0.first == "e" && $0.count >= 2 && $0[1] == parentId }
            let hint = (parentTag?.count ?? 0) >= 3 ? [parentTag![2]] : []
            return FlatNotificationItem(
                id: event.id,
                kind: .reply,
                actorPubkey: event.pubkey,
                referencedEventId: parentId,
                timestamp: event.createdAt,
                relayHints: hint,
                replyTargetIsMine: selfEventIds.contains(parentId)
            )
        }
        // Quote: "q" tag pointing at one of my notes (NIP-18-style quote).
        if let quoteTag = event.tags.first(where: { $0.first == "q" && $0.count >= 2 && selfEventIds.contains($0[1]) }) {
            return FlatNotificationItem(
                id: event.id,
                kind: .quote,
                actorPubkey: event.pubkey,
                referencedEventId: event.id,
                timestamp: event.createdAt,
                quoteEventId: quoteTag[1],
                actorEventId: event.id,
                relayHints: quoteTag.count >= 3 ? [quoteTag[2]] : []
            )
        }
        // Mention: p-tag points at me but it's not a reply or quote of mine.
        if event.tags.contains(where: { $0.first == "p" && $0.count >= 2 && $0[1] == activePubkey }) {
            return FlatNotificationItem(
                id: event.id,
                kind: .mention,
                actorPubkey: event.pubkey,
                referencedEventId: event.id,
                timestamp: event.createdAt
            )
        }
        return nil
    }

    /// A NIP-18 repost of something of mine: kind 6 (a kind-1 note) or kind
    /// 16 (anything else). Both name the target in the same `e` / `a` tags.
    private func classifyRepost(_ event: NostrEvent) -> FlatNotificationItem? {
        let eTag = event.tags.first(where: { $0.first == "e" && $0.count >= 2 })
        guard let owned = ownedEngagementTarget(of: event, eTag: eTag) else { return nil }
        var item = FlatNotificationItem(
            id: event.id,
            kind: .repost,
            actorPubkey: event.pubkey,
            referencedEventId: owned.eventId,
            timestamp: event.createdAt
        )
        item.referencedCoordinate = owned.coordinate
        return item
    }

    // MARK: - Ownership of an engagement target

    /// Whether a repost / reaction / zap targets something of mine, and what
    /// to point the row at. Three signals, strongest first:
    ///
    /// 1. the `e` tag names an id in `selfEventIds`;
    /// 2. an `a` tag names a coordinate under my pubkey — mine by
    ///    construction, no lookup (`NotificationOwnership.coordinate`);
    /// 3. the `e` tag's author slot names me and the event `p`-tags me. This
    ///    is how NIP-25 reactions carry the target's author
    ///    (`["e", id, relay, author]`; this app sends it since #261). Zap
    ///    receipts and kind-1 `e` tags carry no author there.
    ///
    /// `eventId` is empty when the event names my coordinate and no event id;
    /// `coordinate` is set whenever the event carries one of mine, so the row
    /// can open the current version.
    private func ownedEngagementTarget(of event: NostrEvent, eTag: [String]?) -> (eventId: String, coordinate: String?)? {
        let coordinate = NotificationOwnership.coordinate(ownedBy: activePubkey, in: event.tags)
        let eventId = eTag?[1] ?? ""
        if !eventId.isEmpty, selfEventIds.contains(eventId) { return (eventId, coordinate) }
        if coordinate != nil { return (eventId, coordinate) }
        if event.kind != 9735, let eTag,
           NotificationOwnership.authorHint(of: eTag) == activePubkey,
           pTagsMe(event) {
            return (eventId, nil)
        }
        return nil
    }

    private func pTagsMe(_ event: NostrEvent) -> Bool {
        event.tags.contains { $0.first == "p" && $0.count >= 2 && $0[1] == activePubkey }
    }

    /// The event id whose ownership decides this engagement event, by the
    /// same tag each classifier reads. Nil for kinds that are not engagement.
    private func engagementTargetId(of event: NostrEvent) -> String? {
        switch event.kind {
        case 7:
            // NIP-25: last "e" tag is the reaction target.
            return event.tags.last(where: { $0.first == "e" && $0.count >= 2 })?[1]
        case 6, 16, 9735:
            return event.tags.first(where: { $0.first == "e" && $0.count >= 2 })?[1]
        case Nip88.kindPollResponse:
            return Nip88.getPollEventId(event)
        default:
            return nil
        }
    }

    /// Hand an event that classified to nothing to the resolver, when the
    /// reason may be that its target is mine but not known yet: it names me
    /// in a `p` tag and targets an event id outside `selfEventIds`. The event
    /// took no seen slot, so the resolver's re-ingest is an ordinary delivery.
    private func requestTargetResolution(for event: NostrEvent, relayUrl: String, isFromDmRelay: Bool,
                                         isPrivate: Bool, persist: Bool) {
        guard let targetResolver, targetResolver.me == activePubkey,
              event.pubkey != activePubkey,
              let targetId = engagementTargetId(of: event), !targetId.isEmpty,
              !selfEventIds.contains(targetId),
              pTagsMe(event) else { return }
        targetResolver.enqueue(
            targetId: targetId,
            pending: .init(event: event, relayUrl: relayUrl, isFromDmRelay: isFromDmRelay,
                           isPrivate: isPrivate, persist: persist)
        )
    }

    private func classifyReaction(_ event: NostrEvent) -> FlatNotificationItem? {
        // NIP-25: last "e" tag is the reaction target.
        let eTag = event.tags.last(where: { $0.first == "e" && $0.count >= 2 })
        guard let owned = ownedEngagementTarget(of: event, eTag: eTag) else { return nil }
        let refId = owned.eventId
        let raw = event.content.trimmingCharacters(in: .whitespacesAndNewlines)
        let emoji: String
        switch raw {
        case "", "+": emoji = "❤"
        case "-":     emoji = "💔"
        default:      emoji = raw
        }
        // Custom emoji (`:shortcode:`) → look for matching emoji tag for the URL.
        // Kick off an image fetch immediately so the row renders the bitmap
        // instead of literal text.
        var emojiUrl: String? = nil
        if emoji.hasPrefix(":"), emoji.hasSuffix(":") {
            let shortcode = String(emoji.dropFirst().dropLast())
            if let tag = event.tags.first(where: { $0.first == "emoji" && $0.count >= 3 && $0[1] == shortcode }) {
                emojiUrl = tag[2]
                EmojiImageCache.shared.ensureLoaded(tag[2])
            }
        }
        var item = FlatNotificationItem(
            id: event.id,
            kind: .reaction,
            actorPubkey: event.pubkey,
            referencedEventId: refId,
            timestamp: event.createdAt,
            emoji: emoji,
            emojiUrl: emojiUrl
        )
        item.referencedCoordinate = owned.coordinate
        return item
    }

    private func classifyZap(_ event: NostrEvent, isFromDmRelay: Bool) -> FlatNotificationItem? {
        // Receipt must p-tag the recipient.
        guard event.tags.contains(where: { $0.first == "p" && $0.count >= 2 && $0[1] == activePubkey }) else { return nil }
        // Targets one of my events — by id, or by a coordinate under my
        // pubkey, which a receipt may carry instead of an id. A receipt with
        // neither names only me: a profile zap.
        let eTag = event.tags.first(where: { $0.first == "e" && $0.count >= 2 })
        guard let owned = ownedEngagementTarget(of: event, eTag: eTag) else {
            // Paid to me, on no event of mine. With an `e` tag it is a zap on
            // an event that is not (known to be) mine; without one it is a
            // zap to my profile.
            return eTag == nil ? classifyProfileZap(event, isFromDmRelay: isFromDmRelay) : nil
        }
        let refId = owned.eventId

        var sats: Int64 = 0
        if let bolt = event.tags.first(where: { $0.first == "bolt11" && $0.count >= 2 })?[1],
           let decoded = Bolt11.decode(bolt), let amt = decoded.amountSats {
            sats = amt
        }

        // DIP-03 resolution: when the embedded kind-9734 carries a bech32-packed
        // anon tag (`pzap1..._iv1...`) and we have a privkey, decrypt the inner
        // kind-9733 to reveal the real sender + message. Public zaps fall back
        // to the embedded description's pubkey/content. `isFromDmRelay` is kept
        // as a defensive fallback signal for legacy receipts published via the
        // homegrown private-zap path; new DIP-03 receipts arrive on DM relays
        // *and* set the explicit isPrivate flag here.
        let resolved = Nip57.resolveZapSender(receipt: event, recipientPrivkey32: activePrivkey32)
        let actor = resolved?.pubkey ?? event.pubkey
        let message = resolved?.message ?? ""
        let isPrivate = resolved?.isPrivate ?? false

        // If the receipt targets one of our zap polls, surface the chosen option index.
        var zapPollOptionIndex: Int? = nil
        if let pollEvent = eventCache[refId], pollEvent.kind == Nip69.kindZapPoll {
            zapPollOptionIndex = Nip69.getZapPollOptionFromZapReceipt(event)
        }

        var item = FlatNotificationItem(
            id: event.id,
            kind: .zap,
            actorPubkey: actor,
            referencedEventId: refId,
            timestamp: event.createdAt,
            zapSats: sats,
            zapMessage: message,
            isPrivateZap: isPrivate || isFromDmRelay,
            zapPollOptionIndex: zapPollOptionIndex
        )
        item.referencedCoordinate = owned.coordinate
        return item
    }

    /// A zap to my profile: the receipt `p`-tags me (checked by the caller),
    /// carries no `e` tag and names no coordinate of mine. Android's shape
    /// (`NotificationRepository.mergeProfileZap`): the row id is
    /// `profilezap:<receipt id>`, and the receipt must carry an amount above
    /// zero and a zap request the sender can be read from. Unlike a zap on a
    /// note there is nothing else on the row to vouch for it, so a receipt
    /// with no amount or no readable request is dropped rather than shown as
    /// "0 sats from the LN service".
    ///
    /// A receipt whose only target is an `a` coordinate under someone else's
    /// pubkey lands here too, as on Android: the money was still paid to me
    /// (a live stream hosted under the streaming service's key, say), and
    /// dropping it would hide a payment.
    private func classifyProfileZap(_ event: NostrEvent, isFromDmRelay: Bool) -> FlatNotificationItem? {
        guard let bolt = event.tags.first(where: { $0.first == "bolt11" && $0.count >= 2 })?[1],
              let sats = Bolt11.decode(bolt)?.amountSats, sats > 0 else { return nil }
        guard let resolved = Nip57.resolveZapSender(receipt: event, recipientPrivkey32: activePrivkey32),
              !resolved.pubkey.isEmpty else { return nil }
        var item = FlatNotificationItem(
            id: "profilezap:\(event.id)",
            kind: .zap,
            actorPubkey: resolved.pubkey,
            referencedEventId: "",
            timestamp: event.createdAt,
            zapSats: sats,
            zapMessage: resolved.message,
            isPrivateZap: resolved.isPrivate || isFromDmRelay
        )
        item.isProfileZap = true
        return item
    }

    private func classifyPollVote(_ event: NostrEvent) -> FlatNotificationItem? {
        guard let pollId = Nip88.getPollEventId(event), selfEventIds.contains(pollId) else { return nil }
        let optionIds = Nip88.getResponseOptionIds(event)
        guard !optionIds.isEmpty else { return nil }
        return FlatNotificationItem(
            id: event.id,
            kind: .pollVote,
            actorPubkey: event.pubkey,
            referencedEventId: pollId,
            timestamp: event.createdAt,
            voteOptionIds: optionIds
        )
    }

    /// The author of a `.reply` row's immediate parent, when it can be
    /// resolved without a fetch: the cached parent event, else the author
    /// hint in the parent's e-tag (4th element — a NIP-22 lowercase `e`
    /// always carries it; a kind-1 NIP-10 slot holds the "reply"/"root"
    /// marker, which the hex check rejects). Nil when unknown: callers then
    /// keep the row, since the mute policy scopes to the actor, judged
    /// elsewhere.
    private func replyParentAuthor(of item: FlatNotificationItem, source event: NostrEvent) -> String? {
        if let cached = eventCache[item.referencedEventId]?.pubkey {
            return cached
        }
        guard let parentTag = event.tags.first(where: { $0.count >= 4 && $0[0] == "e" && $0[1] == item.referencedEventId }),
              parentTag[3].count == 64, parentTag[3].allSatisfy(\.isHexDigit)
        else { return nil }
        return parentTag[3].lowercased()
    }

    /// Drop every trace of `pubkey` from the in-memory notification state.
    /// Called when the user blocks someone — without this, notifications they
    /// triggered linger in `flatItems` and `eventCache` until cold-launch.
    func purgeAuthor(_ pubkey: String) {
        // Identify sub-thread rows BEFORE pruning eventCache: a reply that
        // answers an event authored by the now-blocked `pubkey` is part of a
        // sub-thread we no longer want (mirrors the ingest-time `.reply`
        // drop). The parent author is resolved from the cache while it is
        // still present. Replies targeting the user's own events are kept —
        // the ingest gate shows those no matter who else is muted (#220).
        let subThreadIds = Set(flatItems.compactMap { item -> String? in
            guard item.kind == .reply, !item.replyTargetIsMine,
                  let ev = eventCache[item.id],
                  replyParentAuthor(of: item, source: ev) == pubkey else { return nil }
            return item.id
        })
        eventCache = eventCache.filter { $0.value.pubkey != pubkey && !subThreadIds.contains($0.key) }
        flatItems.removeAll { $0.actorPubkey == pubkey || subThreadIds.contains($0.id) }
        for (key, replies) in inlineReplies {
            let filtered = replies.filter { $0.pubkey != pubkey }
            if filtered.isEmpty {
                inlineReplies.removeValue(forKey: key)
            } else {
                inlineReplies[key] = filtered
            }
        }
        summary = computeSummary24h()
    }

    /// Drop every in-memory notification whose actor fails the current WoT
    /// snapshot. Called on `.safetyFilterChanged` so enabling WoT (or a graph
    /// recompute shrinking the qualified set) scrubs rows that were ingested
    /// under looser rules — without this they'd render until cold relaunch and
    /// keep inflating the 24h summary. Private (gift-wrap) items keep their
    /// blanket WoT exemption; `inlineReplies` are the user's own optimistic
    /// replies and need no pruning. O(flatItems ≤ cap), runs only on snapshot
    /// installs.
    func purgeNonWotQualified() {
        guard SafetyFilter.shared.snapshot.wotEnabled else { return }
        let dropIds = Set(flatItems.compactMap { item -> String? in
            guard !item.isPrivate, !item.isPrivateZap else { return nil }
            return SafetyFilter.shared.isWotQualified(item.actorPubkey) ? nil : item.id
        })
        guard !dropIds.isEmpty else { return }
        eventCache = eventCache.filter { !dropIds.contains($0.key) }
        flatItems.removeAll { dropIds.contains($0.id) }
        summary = computeSummary24h()
    }

    // MARK: - Summary (last 24h)

    private func computeSummary24h() -> NotificationSummary {
        var s = NotificationSummary()
        let cutoff = Int(Date().timeIntervalSince1970) - 86400
        for item in flatItems where item.timestamp >= cutoff {
            switch item.kind {
            case .reply:    s.replyCount += 1
            case .reaction: s.reactionCount += 1
            case .repost:   s.repostCount += 1
            case .zap:
                s.zapCount += 1
                s.zapSats.addSats(item.zapSats)
            case .mention:  s.mentionCount += 1
            case .quote:    s.quoteCount += 1
            case .dm:       s.dmCount += 1
            case .pollVote:  s.pollVoteCount += 1
            case .pollEnded: s.pollEndedCount += 1
            }
        }
        return s
    }

    // MARK: - Persistence (UserDefaults, scoped by active pubkey)

    private var lastReadKey: String { "notif_last_read_\(activePubkey)" }
    private var latestTsKey: String { "notif_latest_ts_\(activePubkey)" }
    private var selfIdsKey: String { "notif_self_eventids_\(activePubkey)" }
    private var selfStampsKey: String { "notif_self_event_ts_\(activePubkey)" }

    var lastReadTimestamp: Int {
        get { UserDefaults.standard.integer(forKey: lastReadKey) }
        set { UserDefaults.standard.set(newValue, forKey: lastReadKey) }
    }

    var latestNotifTimestamp: Int {
        get { UserDefaults.standard.integer(forKey: latestTsKey) }
    }

    /// True if any non-DM notification has arrived since the user last opened the screen.
    var hasUnread: Bool {
        let last = lastReadTimestamp
        for item in flatItems where item.kind != .dm {
            if item.timestamp > last { return true }
        }
        return false
    }

    func markAllRead() {
        let now = Int(Date().timeIntervalSince1970)
        let candidate = max(latestNotifTimestamp, now)
        lastReadTimestamp = candidate
    }

    func persistSelfEventIds() {
        UserDefaults.standard.set(Array(selfEventIds), forKey: selfIdsKey)
        selfEventCreatedAt = selfEventCreatedAt.filter { selfEventIds.contains($0.key) }
        UserDefaults.standard.set(selfEventCreatedAt, forKey: selfStampsKey)
    }

    private func bumpLatestTimestamp(_ ts: Int) {
        if ts > latestNotifTimestamp {
            UserDefaults.standard.set(ts, forKey: latestTsKey)
        }
    }

    // MARK: - Internal

    private func insertSeen(_ id: String) -> Bool {
        if seenEventIds.contains(id) { return false }
        seenEventIds.insert(id)
        seenOrder.append(id)
        if seenOrder.count > Self.seenCap {
            let drop = seenOrder.count - Self.seenCap
            for old in seenOrder.prefix(drop) { seenEventIds.remove(old) }
            seenOrder.removeFirst(drop)
        }
        return true
    }
}
