import Foundation
import ObjectBox

actor EventStore {
    static let shared = EventStore()

    private var box: Box<EventEntity>?

    // 1068, 1018, 6969 are NIP-88 polls / poll responses and NIP-69 zap polls.
    // 10030 / 30030 are NIP-30 user emoji list / emoji set (custom emoji packs).
    // 30023 is NIP-23 long-form articles.
    // 5 is NIP-09 deletion requests, persisted so the DeletionTracker can
    // re-seed from disk on launch. 1111 is NIP-22 comments (replies scoped to
    // an external item or event). 16 is a NIP-18 generic repost, kept so a
    // repost notification of a picture / video / recipe survives a relaunch
    // (`loadNotifications`); no feed read path queries it.
    private static let persistedKinds: Set<Int> = [0, 1, 5, 6, 7, 16, 9735, 10002, 10012, 10030, 20, 21, 22, 30000, 30002, 30003, 30004, 30023, 30030, 1068, 1018, 6969, 1111, 34235, 34236]

    /// Kinds retained on disk *even for a blocked author* so the block-list
    /// settings UI, name/avatar resolution, and installed emoji packs keep
    /// working (and toggling a block back off is instant). Everything else from
    /// a blocked author — notes, reposts, reactions, zaps, media, polls — is
    /// dropped at `persist` so it can never surface from any read path.
    private static let blockExemptKinds: Set<Int> = [0, 10002, 10012, 10030, 30030, 30000, 30002, 30003]

    /// Whether an event survives the block filter at persistence time. Pure +
    /// testable: an exempt-kind always survives; otherwise it survives only if
    /// its author (or a kind-6 repost's inner author) isn't blocked.
    static func survivesBlock(_ event: NostrEvent) -> Bool {
        if blockExemptKinds.contains(event.kind) { return true }
        return !SafetyFilter.shared.isHardBlocked(event: event)
    }

    private func ensureBox() -> Box<EventEntity>? {
        if box == nil {
            box = ObjectBoxSetup.store.box(for: EventEntity.self)
        }
        return box
    }

    // MARK: - Write

    /// False when they couldn't be written (a full disk, or the store didn't open).
    /// Events this store doesn't keep don't count as a failure.
    @discardableResult
    func persist(_ events: [NostrEvent]) -> Bool {
        // Record quote edges before the kind filter: a quote chain is only
        // discoverable one link at a time, and the link from a note to the one
        // it quotes lives inside that note. Losing it — retracted, or on no
        // relay we can reach — takes everything below it with it, unless the
        // edge was written down while we had the note. NIP-18 requires the
        // `q` tag, so this reads tags rather than parsing content.
        for event in events {
            for tag in event.tags where tag.count >= 2 && tag[0] == "q" && !tag[1].isEmpty {
                // NIP-18 lets a `q` name an addressable coordinate
                // ("34236:pubkey:d"), not just an event id. QuoteGraph is
                // keyed by event id — a coordinate recorded here would never
                // match a real id and could collide with one. Coordinate
                // quotes surface through the addressable path (VideoCache /
                // the video reader) instead.
                guard Nip71.parseCoordinate(tag[1]) == nil else { continue }
                QuoteGraph.shared.record(
                    eventId: event.id,
                    quotedId: tag[1],
                    quotedAuthor: tag.count >= 4 && !tag[3].isEmpty ? tag[3] : nil
                )
            }
        }

        guard let box = ensureBox() else { return false }
        let eligible = events.filter { Self.persistedKinds.contains($0.kind) }
        guard !eligible.isEmpty else { return true }

        // Dedupe within the batch — multiple sources (live subscription, profile
        // backfill, thread hydrator) often hand us the same event in the same
        // 200ms `EventPersistQueue` flush window. Without this dedup the unique
        // constraint on `EventEntity.eventId` aborts the entire put on the
        // first duplicate and the rest of the batch is dropped.
        var seen = Set<String>()
        var unique: [NostrEvent] = []
        unique.reserveCapacity(eligible.count)
        for e in eligible where seen.insert(e.id).inserted {
            unique.append(e)
        }

        // Skip events already on disk. Nostr events are immutable (signed),
        // so the on-disk row is authoritative; re-inserting the same event
        // is wasted work and would trigger the unique constraint.
        //
        // Chunk the isIn() query: ObjectBox builds the predicate as a recursive
        // OR tree, which blows the stack at ~200+ items. 100-item chunks keep
        // recursion depth well within limits.
        let ids = unique.map(\.id)
        var existingIds = Set<String>()
        let chunkSize = 100
        var chunkStart = 0
        while chunkStart < ids.count {
            let chunk = Array(ids[chunkStart ..< min(chunkStart + chunkSize, ids.count)])
            if let q = try? box.query({ EventEntity.eventId.isIn(chunk) }).build(),
               let found = try? q.find() {
                existingIds.formUnion(found.map(\.eventId))
            }
            chunkStart += chunkSize
        }

        let deduped = existingIds.isEmpty ? unique : unique.filter { !existingIds.contains($0.id) }
        guard !deduped.isEmpty else { return true }

        // Block at the source: a blocked author's content must never reach disk,
        // no matter which read path later reseeds it (feed, thread cache, quoted
        // note, notifications). This is the single chokepoint that makes the
        // scattered render-time `shouldDrop` checks belt-and-suspenders rather
        // than load-bearing. Exempt kinds (profile / relay / emoji / lists) are
        // retained so block-list UI and name resolution still work.
        let toPut = deduped.filter { Self.survivesBlock($0) }
        guard !toPut.isEmpty else { return true }
        let entities = toPut.map { EventEntity(from: $0) }
        do {
            try box.put(entities)
            return true
        } catch {
            return false
        }
    }

    // MARK: - Read

    /// Load persisted kind-5 deletion events so `DeletionTracker` can
    /// re-seed its deleted-ids set on launch without waiting for the live
    /// subscription to deliver them.
    func loadDeletionEvents() -> [NostrEvent] {
        guard let box = ensureBox() else { return [] }
        do {
            let query = try box.query {
                EventEntity.kind == Nip09.kindDeletion
            }.build()
            let entities = try query.find(offset: 0, limit: 5000)
            return entities.compactMap { $0.toNostrEvent() }
        } catch {
            return []
        }
    }

    /// Seed the home/feed cache from disk. `excludingEventIds` filters out
    /// gift-wrap-materialized private replies/reactions so they never bleed
    /// into the public timeline — `PrivateInteractionStore` is the source of
    /// truth for that set and the caller passes its current snapshot.
    /// Kind-30023 events, newest first. The recipe feed seeds from this so
    /// the first paint is local — no network. Callers still run the events
    /// through `RecipeRepository.deduped` / `RecipeParser.isRecipe`; this
    /// returns the raw kind, including plain articles that share it.
    ///
    /// `ObjectBoxSetup.store` is a force-unwrap and crashes if `setUp()`
    /// has not run. Tests (and any pre-setup read) get an empty array.
    func seedRecipes(limit: Int = 2000) -> [NostrEvent] {
        guard ObjectBoxSetup.store != nil, let box = ensureBox() else { return [] }
        do {
            let query = try box.query { EventEntity.kind == 30023 }
                .ordered(by: EventEntity.createdAt, flags: .descending)
                .build()
            let entities = try query.find(offset: 0, limit: limit)
            return entities.compactMap { $0.toNostrEvent() }
        } catch {
            return []
        }
    }

    /// Recipe packs (kind 30004), newest first. Other lists use the same kind, so the
    /// caller checks what's a pack.
    func seedRecipePacks(limit: Int = 500) -> [NostrEvent] {
        guard ObjectBoxSetup.store != nil, let box = ensureBox() else { return [] }
        do {
            let query = try box.query { EventEntity.kind == 30004 }
                .ordered(by: EventEntity.createdAt, flags: .descending)
                .build()
            return try query.find(offset: 0, limit: limit).compactMap { $0.toNostrEvent() }
        } catch {
            return []
        }
    }

    func seedCache(limit: Int = 2000, excludingEventIds: Set<String> = []) -> [NostrEvent] {
        guard let box = ensureBox() else { return [] }
        do {
            let query = try box.query {
                EventEntity.kind == 1 || EventEntity.kind == 6 || EventEntity.kind == 20
                    || EventEntity.kind == Nip88.kindPoll || EventEntity.kind == Nip69.kindZapPoll
                    || EventEntity.kind == Nip22.kindComment
            }
            .ordered(by: EventEntity.createdAt, flags: .descending)
            .build()
            let entities = try query.find(offset: 0, limit: limit)
            let events = entities.compactMap { $0.toNostrEvent() }
            if excludingEventIds.isEmpty { return events }
            return events.filter { !excludingEventIds.contains($0.id) }
        } catch {
            return []
        }
    }

    /// Feed events strictly older than `before` (`createdAt`), newest-first.
    /// Mirrors `seedCache` but with a `createdAt < before` cursor so the feed
    /// can page scroll-back history in from disk. The caller filters by follows
    /// / renderability in Swift (same as the seed path's consumer).
    func loadOlder(before: Int, limit: Int = 400, excludingEventIds: Set<String> = []) -> [NostrEvent] {
        guard let box = ensureBox() else { return [] }
        do {
            let query = try box.query {
                (EventEntity.kind == 1 || EventEntity.kind == 6 || EventEntity.kind == 20
                    || EventEntity.kind == Nip88.kindPoll || EventEntity.kind == Nip69.kindZapPoll
                    || EventEntity.kind == Nip22.kindComment)
                    && EventEntity.createdAt < before
            }
            .ordered(by: EventEntity.createdAt, flags: .descending)
            .build()
            let entities = try query.find(offset: 0, limit: limit)
            let events = entities.compactMap { $0.toNostrEvent() }
            if excludingEventIds.isEmpty { return events }
            return events.filter { !excludingEventIds.contains($0.id) }
        } catch {
            return []
        }
    }

    /// Returns cached kind:6/7/9735 engagement events whose tags include any of
    /// `targetIds` as an `e` tag. Used to seed the engagement counts for a
    /// thread or feed view from disk so the user sees their last-known state
    /// instantly and the relay subscription only has to deliver deltas.
    func loadEngagement(forTargetIds targetIds: Set<String>) -> [NostrEvent] {
        guard let box = ensureBox(), !targetIds.isEmpty else { return [] }
        // Tag JSON is opaque to ObjectBox queries — the cheapest pre-filter is
        // a substring `contains` on any one target id, then per-event tag walk
        // in Swift. For a thread of N replies that's ~N substring scans of the
        // candidate set, which beats reading the entire engagement table.
        var out: [NostrEvent] = []
        var seenIds = Set<String>()
        for target in targetIds {
            do {
                let query = try box.query {
                    (EventEntity.kind == 6 || EventEntity.kind == 7 || EventEntity.kind == 9735)
                    && EventEntity.tags.contains(target)
                }.build()
                let candidates = try query.find(offset: 0, limit: 5000)
                for entity in candidates {
                    guard let event = entity.toNostrEvent(), !seenIds.contains(event.id) else { continue }
                    let matchesTarget = event.tags.contains { tag in
                        tag.count >= 2 && tag[0] == "e" && targetIds.contains(tag[1])
                    }
                    if matchesTarget {
                        seenIds.insert(event.id)
                        out.append(event)
                    }
                }
            } catch {
                continue
            }
        }
        return out
    }

    /// Returns cached poll votes (kind-1018 responses) and zap receipts
    /// (kind-9735) whose tags point at any of `pollIds`. Used to disk-seed
    /// `PollTallyRepository` so a previously-seen poll renders its full tally
    /// instantly on cold start — and so the user's own prior vote is detected
    /// before the live subscription returns (driving the "already voted →
    /// results, no re-vote" gate). Mirrors `loadEngagement`'s substring
    /// pre-filter + Swift tag-walk. Target rule matches the live ingest path:
    /// kind-1018 → first `e` tag; kind-9735 → last non-`mention` `e` tag.
    func loadPollVotes(forPollIds pollIds: Set<String>) -> [NostrEvent] {
        guard let box = ensureBox(), !pollIds.isEmpty else { return [] }
        var out: [NostrEvent] = []
        var seenIds = Set<String>()
        for target in pollIds {
            do {
                let query = try box.query {
                    (EventEntity.kind == Nip88.kindPollResponse || EventEntity.kind == 9735)
                    && EventEntity.tags.contains(target)
                }.build()
                let candidates = try query.find(offset: 0, limit: 5000)
                for entity in candidates {
                    guard let event = entity.toNostrEvent(), !seenIds.contains(event.id) else { continue }
                    let matches: Bool
                    if event.kind == Nip88.kindPollResponse {
                        matches = Nip88.getPollEventId(event).map { pollIds.contains($0) } ?? false
                    } else {
                        let eTargets = event.tags.compactMap { tag -> String? in
                            guard tag.count >= 2, tag[0] == "e" else { return nil }
                            if tag.count >= 4, tag[3] == "mention" { return nil }
                            return tag[1]
                        }
                        matches = eTargets.last.map { pollIds.contains($0) } ?? false
                    }
                    if matches {
                        seenIds.insert(event.id)
                        out.append(event)
                    }
                }
            } catch {
                continue
            }
        }
        return out
    }

    /// Per-target reply counts from disk: how many cached kind:1 events reply to
    /// each of `targetIds`. Count-only (no `NostrEvent` materialization) because
    /// the feed card renders just a reply *number* — this lets the feed seed a
    /// last-known reply count on a cold open without the cost of walking the
    /// whole reply table into objects. Attribution mirrors the engagement-ingest
    /// rule: a reply belongs to its last non-`mention` `e`-target. A NIP-18 quote
    /// (`q`-tag pointing at a tracked note) is a quote, not a reply, so it's
    /// excluded — same as `EngagementRepository.ingest`.
    func loadReplyCounts(forTargetIds targetIds: Set<String>) -> [String: Int] {
        guard let box = ensureBox(), !targetIds.isEmpty else { return [:] }
        var counts: [String: Int] = [:]
        var seenIds = Set<String>()
        for target in targetIds {
            do {
                // Comments count too, so the seed matches what the live
                // subscription will report — otherwise the card's count
                // jumps the moment the REQ lands.
                let query = try box.query {
                    (EventEntity.kind == 1 || EventEntity.kind == Nip22.kindComment)
                        && EventEntity.tags.contains(target)
                }.build()
                let candidates = try query.find(offset: 0, limit: 5000)
                for entity in candidates {
                    guard let event = entity.toNostrEvent(), seenIds.insert(event.id).inserted else { continue }
                    // A quote targeting a tracked note is not a reply.
                    let isQuote = event.tags.contains { $0.count >= 2 && $0[0] == "q" && targetIds.contains($0[1]) }
                    if isQuote { continue }
                    // Attribute to the immediate parent only, as the live
                    // `EngagementRepository.ingest` does: a comment names it
                    // in the lowercase `e`, a kind-1 reply in the last
                    // non-mention `e`. A comment deep under a tracked root
                    // (`E` = root) is not a direct reply to it, the same way
                    // a nested kind-1 reply carrying the root `e` is not.
                    let parent: String?
                    if event.kind == Nip22.kindComment {
                        parent = Nip22.parentEventId(of: event)
                    } else {
                        parent = event.tags.last { tag in
                            guard tag.count >= 2, tag[0] == "e" else { return false }
                            return !(tag.count >= 4 && tag[3] == "mention")
                        }?[1]
                    }
                    guard let primary = parent,
                          primary != event.id,
                          targetIds.contains(primary) else { continue }
                    counts[primary, default: 0] += 1
                }
            } catch {
                continue
            }
        }
        return counts
    }

    /// Returns cached kind:1 events that are part of the thread anchored at `rootId`:
    /// the root itself plus any event whose tags contain `["e", rootId, ...]`.
    /// Falls back to scanning all kind:1 events client-side because tags are stored as JSON.
    func loadThreadCache(rootId: String) -> [NostrEvent] {
        guard let box = ensureBox() else { return [] }
        do {
            let query = try box.query {
                (EventEntity.kind == 1 || EventEntity.kind == Nip22.kindComment)
                    && EventEntity.tags.contains(rootId)
            }.build()
            let entities = try query.find(offset: 0, limit: 5000)
            var results = entities.compactMap { $0.toNostrEvent() }
            // Also pull the root itself if it isn't matched by tag substring (i.e. it's the root note).
            if !results.contains(where: { $0.id == rootId }) {
                let rootQuery = try box.query { EventEntity.eventId == rootId }.build()
                if let entity = try rootQuery.findFirst(), let event = entity.toNostrEvent() {
                    results.append(event)
                }
            }
            return results
        } catch {
            return []
        }
    }

    /// Cached replies (kinds 1 and 1111) whose lowercase `e` tags name one of
    /// `eventIds`. Finds what `loadThreadCache` can't: replies that don't name
    /// the thread's root.
    func loadReplies(toEventIds eventIds: Set<String>) -> [NostrEvent] {
        guard let box = ensureBox() else { return [] }
        var out: [String: NostrEvent] = [:]
        for id in eventIds {
            guard let entities = try? box.query({
                (EventEntity.kind == 1 || EventEntity.kind == Nip22.kindComment)
                    && EventEntity.tags.contains(id)
            }).build().find(offset: 0, limit: 5000) else { continue }
            for entity in entities where out[entity.eventId] == nil {
                guard let event = entity.toNostrEvent(),
                      event.tags.contains(where: { $0.count >= 2 && $0[0] == "e" && $0[1] == id })
                else { continue }
                out[event.id] = event
            }
        }
        return Array(out.values)
    }

    /// Returns cached notification-relevant events (kinds 1/1111/6/16/7/9735) that target the given
    /// pubkey, ordered by `createdAt` desc. Tags are stored as a JSON blob — we use a
    /// substring `contains(pubkey)` filter at the DB level to narrow candidates, then
    /// confirm tag-by-tag in Swift since the substring may also hit authors-of-content etc.
    func loadNotifications(pubkey: String, selfEventIds: Set<String>, limit: Int = 500) -> [NostrEvent] {
        guard let box = ensureBox() else { return [] }
        do {
            let query = try box.query {
                (EventEntity.kind == 1 || EventEntity.kind == Nip22.kindComment ||
                 EventEntity.kind == 6 || EventEntity.kind == 16 ||
                 EventEntity.kind == 7 || EventEntity.kind == 9735) &&
                EventEntity.tags.contains(pubkey)
            }
            .ordered(by: EventEntity.createdAt, flags: .descending)
            .build()
            let candidates = try query.find(offset: 0, limit: 4000)
            var out: [NostrEvent] = []
            out.reserveCapacity(min(candidates.count, limit))
            for entity in candidates {
                guard let event = entity.toNostrEvent() else { continue }
                var match = false
                for tag in event.tags {
                    guard tag.count >= 2 else { continue }
                    switch tag[0] {
                    // Uppercase `P`/`E` are a NIP-22 comment's root scope:
                    // a comment deep under my note names me and my note
                    // only there, which is how `classifyComment` finds it.
                    case "p" where tag[1] == pubkey, "P" where tag[1] == pubkey: match = true
                    case "e" where selfEventIds.contains(tag[1]),
                         "E" where selfEventIds.contains(tag[1]): match = true
                    case "q" where selfEventIds.contains(tag[1]): match = true
                    default: break
                    }
                    if match { break }
                }
                if match {
                    out.append(event)
                    if out.count >= limit { break }
                }
            }
            return out
        } catch {
            return []
        }
    }

    /// Cached kind-1018 poll responses that vote on one of `pollIds`, newest
    /// first. Its own query, keyed on the poll id: a vote need not name the
    /// poll's author in a `p` tag, so `loadNotifications`' pubkey pre-filter
    /// cannot find it. Without this a vote notified once and was gone after
    /// the next launch, although it was on disk.
    func loadPollVotes(pollIds: Set<String>, limit: Int = 500) -> [NostrEvent] {
        guard let box = ensureBox(), !pollIds.isEmpty else { return [] }
        do {
            let query = try box.query { EventEntity.kind == Nip88.kindPollResponse }
                .ordered(by: EventEntity.createdAt, flags: .descending)
                .build()
            let candidates = try query.find(offset: 0, limit: 4000)
            var out: [NostrEvent] = []
            for entity in candidates {
                guard let event = entity.toNostrEvent(),
                      let pollId = Nip88.getPollEventId(event),
                      pollIds.contains(pollId) else { continue }
                out.append(event)
                if out.count >= limit { break }
            }
            return out
        } catch {
            return []
        }
    }

    /// Latest createdAt across cached notification-relevant kinds for the given pubkey.
    /// Drives the `since` cursor on the live-relay backfill query.
    func newestNotificationTimestamp(pubkey: String, selfEventIds: Set<String>) -> Int? {
        loadNotifications(pubkey: pubkey, selfEventIds: selfEventIds, limit: 1).first?.createdAt
    }

    // MARK: - Author lookups

    /// Bulk fetch of cached events by id, in arbitrary order. Used to seed the
    /// note-list feed before falling back to relays. Single indexed query
    /// against `EventEntity.eventId` (unique-indexed) — was an N+1 loop.
    func eventsByIds(_ ids: [String]) -> [NostrEvent] {
        guard let box = ensureBox(), !ids.isEmpty else { return [] }
        do {
            let query = try box.query { EventEntity.eventId.isIn(ids) }.build()
            return try query.find().compactMap { $0.toNostrEvent() }
        } catch {
            return []
        }
    }

    /// Most-recent kind-1 events by a given author. Used by the spam scorer to feed up to N
    /// recent notes from the same pubkey through the feature extractor.
    func loadRecentByAuthor(pubkey: String, limit: Int = 5) -> [NostrEvent] {
        guard let box = ensureBox() else { return [] }
        do {
            let query = try box.query {
                EventEntity.kind == 1 && EventEntity.pubkey == pubkey
            }
            .ordered(by: EventEntity.createdAt, flags: .descending)
            .build()
            let entities = try query.find(offset: 0, limit: limit)
            return entities.compactMap { $0.toNostrEvent() }
        } catch {
            return []
        }
    }

    /// Most-recent events of the given kinds by a single author. Lets the profile
    /// tab seed the Notes / Replies lists from cache so the user sees their
    /// latest content instantly while the relay round-trip catches up.
    /// Filters kind in Swift after the query because ObjectBox-Swift's int
    /// `isIn` semantics aren't straightforward; the over-fetch is bounded by
    /// `limit * 4` which is still cheap for a single author's events.
    func loadRecentByAuthor(pubkey: String, kinds: [Int], limit: Int) -> [NostrEvent] {
        guard let box = ensureBox(), !kinds.isEmpty else { return [] }
        do {
            let kindSet = Set(kinds)
            let query = try box.query { EventEntity.pubkey == pubkey }
                .ordered(by: EventEntity.createdAt, flags: .descending)
                .build()
            let entities = try query.find(offset: 0, limit: limit * 4)
            return entities
                .compactMap { $0.toNostrEvent() }
                .filter { kindSet.contains($0.kind) }
                .prefix(limit)
                .map { $0 }
        } catch {
            return []
        }
    }

    /// Remove every cached event by `pubkey`, plus any kind-6 repost that wraps
    /// `pubkey`'s content. Called on block so the author's existing notes — and
    /// other people's reposts of them — disappear from feed reseeds, thread
    /// caches, and notification hydration.
    @discardableResult
    func removeByAuthor(_ pubkey: String) -> Int {
        guard let box = ensureBox() else { return 0 }
        var removed = 0
        do {
            let query = try box.query { EventEntity.pubkey == pubkey }.build()
            removed += try Int(query.remove())
        } catch {}

        // Kind-6 reposts are authored by the reposter, so the query above misses
        // them. Find reposts that mention `pubkey` (tag JSON substring is the
        // cheapest pre-filter), confirm the inner author in Swift, then delete.
        do {
            let repostQuery = try box.query {
                EventEntity.kind == 6 && EventEntity.tags.contains(pubkey)
            }.build()
            let candidates = try repostQuery.find(offset: 0, limit: 5000)
            let stale = candidates.filter { entity in
                guard let event = entity.toNostrEvent() else { return false }
                return SafetyFilter.repostInnerPubkey(event) == pubkey
            }
            if !stale.isEmpty {
                try box.remove(stale)
                removed += stale.count
            }
        } catch {}
        return removed
    }

    /// Sweep on login / mute-list sync: purge on-disk content for every author
    /// already on the block list. `persist` drops *new* blocked content and
    /// `removeByAuthor` handles *newly*-blocked authors, but neither covers
    /// content persisted before this author was blocked (or before this filter
    /// shipped). Idempotent and cheap when the block set is small.
    func removeBlockedAuthors(_ pubkeys: Set<String>) {
        guard !pubkeys.isEmpty, ensureBox() != nil else { return }
        for pubkey in pubkeys {
            _ = removeByAuthor(pubkey)
        }
    }

    // MARK: - Emoji (NIP-30)

    /// Cached kind-10030 (user emoji list, replaceable) and kind-30030 packs
    /// authored by `pubkey`. Returns `(userList, ownPacks)` so the caller can
    /// replay them through its in-memory ingest before any network round-trip.
    func loadEmojiState(pubkey: String) -> (userList: NostrEvent?, ownPacks: [NostrEvent]) {
        guard let box = ensureBox() else { return (nil, []) }
        do {
            let listQuery = try box.query {
                EventEntity.kind == 10030 && EventEntity.pubkey == pubkey
            }
            .ordered(by: EventEntity.createdAt, flags: .descending)
            .build()
            let userList = try listQuery.findFirst()?.toNostrEvent()

            let packQuery = try box.query {
                EventEntity.kind == 30030 && EventEntity.pubkey == pubkey
            }.build()
            let ownPacks = try packQuery.find(offset: 0, limit: 200).compactMap { $0.toNostrEvent() }
            return (userList, ownPacks)
        } catch {
            return (nil, [])
        }
    }

    /// Cached kind-30030 packs matching any of the given `30030:<pubkey>:<d>` addresses.
    /// Filters in Swift after a kind-scoped query because the d-tag lives inside the
    /// JSON tag blob (not a top-level indexed column).
    func loadEmojiPacksByAddress(_ addrs: [String]) -> [NostrEvent] {
        guard let box = ensureBox(), !addrs.isEmpty else { return [] }
        // Parse "30030:<pubkey>:<d>" → (pubkey, dTag) lookup.
        var wanted: [String: Set<String>] = [:]  // pubkey → dTags
        for addr in addrs {
            let parts = addr.split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false).map(String.init)
            guard parts.count == 3, parts[0] == "30030" else { continue }
            wanted[parts[1], default: []].insert(parts[2])
        }
        guard !wanted.isEmpty else { return [] }
        do {
            let pubkeys = Array(wanted.keys)
            let query = try box.query {
                EventEntity.kind == 30030 && EventEntity.pubkey.isIn(pubkeys)
            }.build()
            let candidates = try query.find(offset: 0, limit: 1000)
            return candidates.compactMap { entity -> NostrEvent? in
                guard let event = entity.toNostrEvent() else { return nil }
                guard let dTag = event.tags.first(where: { $0.count >= 2 && $0[0] == "d" })?[1] else { return nil }
                return wanted[event.pubkey]?.contains(dTag) == true ? event : nil
            }
        } catch {
            return []
        }
    }

    /// Load the newest persisted version of an addressable (NIP-33) event by
    /// its `(kind, author, d-tag)` coordinate. The `d` tag lives inside the
    /// opaque JSON `tags` column, so candidates are narrowed by kind + pubkey
    /// in the query and the d-tag match happens in Swift — mirrors
    /// `loadEmojiPacksByAddress`. Replaceable events can have several versions
    /// on disk (each has a distinct event id), so the max `createdAt` wins.
    func loadAddressable(kind: Int, author: String, dTag: String) -> NostrEvent? {
        loadVersions(kind: kind, author: author, dTag: dTag).max(by: { $0.createdAt < $1.createdAt })
    }

    /// Every persisted version of an addressable event.
    func loadVersions(kind: Int, author: String, dTag: String) -> [NostrEvent] {
        guard let box = ensureBox() else { return [] }
        do {
            let query = try box.query {
                EventEntity.kind == kind && EventEntity.pubkey == author
            }.build()
            let candidates = try query.find(offset: 0, limit: 500)
            return candidates
                .compactMap { $0.toNostrEvent() }
                .filter { event in
                    event.tags.first(where: { $0.count >= 2 && $0[0] == "d" })?[1] == dTag
                }
        } catch {
            return []
        }
    }

    // MARK: - Maintenance

    /// Drop every cached event. Called from `AppDataWipe` on logout. Leaves
    /// the box itself open so the next login can immediately persist again.
    func removeAll() {
        guard let box = ensureBox() else { return }
        try? box.removeAll()
    }

    func prune(maxAgeDays: Int = 90, maxEvents: Int = 50_000, protectedPubkey: String? = nil) {
        guard let box = ensureBox() else { return }
        do {
            let count = try box.count()
            guard count > maxEvents else { return }

            let cutoff = Int(Date().timeIntervalSince1970) - maxAgeDays * 86400
            // Recipes go too, so the Recipes tab has to fetch the older ones again.
            UserDefaults.standard.set(cutoff, forKey: RecipeFeedCoverage.prunedKey)
            if let pk = protectedPubkey {
                let query = try box.query {
                    EventEntity.createdAt < cutoff && EventEntity.pubkey.isNotEqual(to: pk)
                }.build()
                _ = try query.remove()
            } else {
                let query = try box.query {
                    EventEntity.createdAt < cutoff
                }.build()
                _ = try query.remove()
            }
        } catch {}
    }
}
