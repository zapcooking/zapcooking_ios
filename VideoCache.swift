import Foundation

/// Fetch + cache layer for NIP-71 video, keyed by the coordinate
/// `"kind:author:d"`. Mirrors `ArticleCache`'s three-tier lookup — in-memory
/// cache, local ObjectBox event store, then a relay fan-out — with the
/// addressable twist that 34235/34236 are replaceable, so the highest
/// `created_at` wins.
///
/// Relay ladder per the cross-client plan: the naddr's hint relays first,
/// then the app's default fallbacks; the broader retry adds the user's
/// scored outbox relays plus `wss://relay.divine.video` (where Divine's
/// addressable videos live). Never damus, never nostr.band.
@MainActor
final class VideoCache {
    static let shared = VideoCache()
    private var cache: [String: NostrEvent] = [:]
    private var inflight: [String: Task<NostrEvent?, Never>] = [:]

    private static let divineRelay = "wss://relay.divine.video"

    private static let defaultRelays = RelayDefaults.fallbacks

    /// Second-pass fallbacks consulted when the embedded hint + defaults come
    /// back empty. Same breadth-oriented list as `ArticleCache`.
    private static let extraRelays = [
        "wss://nostr.wine",
        "wss://relay.snort.social",
        "wss://offchain.pub",
        "wss://relay.nostr.bg",
        "wss://nostr-pub.wellorder.net",
        "wss://eden.nostr.land"
    ]

    static func coordinate(kind: Int, author: String, dTag: String) -> String {
        "\(kind):\(author):\(dTag)"
    }

    func cached(author: String, dTag: String, kind: Int) -> NostrEvent? {
        cache[Self.coordinate(kind: kind, author: author, dTag: dTag)]
    }

    /// Store a video event, keeping the newest version when relays disagree
    /// about which revision of the replaceable event is current. Regular
    /// 21/22 posts have no `d` tag and aren't cached here — they already
    /// flow through the note surfaces.
    func store(_ event: NostrEvent) {
        guard let coordinate = Nip71.coordinate(of: event) else { return }
        let key = Self.coordinate(
            kind: coordinate.kind, author: coordinate.pubkey, dTag: coordinate.dTag
        )
        if let existing = cache[key], existing.createdAt >= event.createdAt { return }
        cache[key] = event
    }

    /// First-attempt fetch: in-memory cache, then the local ObjectBox store
    /// (34235/34236 are persisted, so a video the user already opened is
    /// free), then the hint + default relay fan-out.
    func fetch(author: String, dTag: String, kind: Int, relayHints: [String]) async -> NostrEvent? {
        let key = Self.coordinate(kind: kind, author: author, dTag: dTag)
        if let cached = cache[key] { return cached }
        if Nip71.isAddressableVideoKind(kind),
           let stored = await EventStore.shared.loadAddressable(kind: kind, author: author, dTag: dTag) {
            cache[key] = stored
            return stored
        }
        if let existing = inflight[key] { return await existing.value }
        return await runFetch(author: author, dTag: dTag, kind: kind, relayHints: relayHints, attempt: 0)
    }

    /// Forced retry — widens the relay set with the user's outbox-scored
    /// relays, Divine's relay (addressable kinds only), and the extra
    /// fallback list. Used by the tap-to-retry affordance and the card's one
    /// automatic redundancy retry.
    func refetch(author: String, dTag: String, kind: Int, relayHints: [String], attempt: Int) async -> NostrEvent? {
        let key = Self.coordinate(kind: kind, author: author, dTag: dTag)
        if let cached = cache[key] { return cached }
        if let existing = inflight[key] { return await existing.value }
        return await runFetch(author: author, dTag: dTag, kind: kind, relayHints: relayHints, attempt: attempt)
    }

    private func runFetch(author: String, dTag: String, kind: Int, relayHints: [String], attempt: Int) async -> NostrEvent? {
        let key = Self.coordinate(kind: kind, author: author, dTag: dTag)
        let task = Task<NostrEvent?, Never> { [weak self] in
            guard let self else { return nil }
            let addressable = Nip71.isAddressableVideoKind(kind)
            let relays = self.relayList(hints: relayHints, attempt: attempt, addressable: addressable)
            // Retries get a longer window — broader relay sets contain slower
            // peers. Matches ArticleCache / QuotedNoteCache.
            let timeout: TimeInterval = attempt == 0 ? 6 : 10
            var filter = NostrFilter()
            // Query both kinds of the family — some clients mislabel the
            // kind when they build naddrs.
            filter.kinds = addressable
                ? [Nip71.kindAddressableVideo, Nip71.kindAddressableShortVideo]
                : [Nip71.kindVideoHorizontal, Nip71.kindVideoVertical]
            filter.authors = [author]
            if !dTag.isEmpty { filter.dTags = [dTag] }
            let events = await RelayPool.query(relays: relays, filter: filter, timeout: timeout)
            // Replaceable: relays can hold different revisions — newest wins.
            return events
                .filter { event in
                    Nip71.isVideoKind(event.kind) && event.pubkey == author
                        && (dTag.isEmpty || Nip71.dTag(of: event) == dTag)
                }
                .max(by: { $0.createdAt < $1.createdAt })
        }
        inflight[key] = task
        let result = await task.value
        inflight[key] = nil
        if let result {
            store(result)
            await EventStore.shared.persist([result])
        }
        return result
    }

    private func relayList(hints: [String], attempt: Int, addressable: Bool) -> [String] {
        var seen = Set<String>()
        var out: [String] = []

        func append(_ url: String) {
            guard let canon = RelayUrlValidator.canonicalize(url) else { return }
            if seen.insert(canon).inserted { out.append(canon) }
        }

        for r in hints { append(r) }
        for r in Self.defaultRelays { append(r) }

        if attempt > 0 {
            if let pubkey = NostrKey.load()?.pubkey,
               let board = RelayScoreBoard.load(pubkey: pubkey) {
                for entry in board.scoredRelays.prefix(6) { append(entry.url) }
            }
            // Divine's own relay holds its addressable videos; regular 21/22
            // spread across general relays and don't need it.
            if addressable { append(Self.divineRelay) }
            for r in Self.extraRelays { append(r) }
        }

        let cap = attempt == 0 ? 6 : 12
        return Array(out.prefix(cap))
    }
}
