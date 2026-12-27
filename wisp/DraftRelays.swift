import Foundation

/// The relay calls drafts need, as values, so tests and the DEBUG harness can
/// answer them from memory.
struct DraftRelays {
    /// Every relay's answer, not just the first one's: a delete may be on the
    /// slowest relay.
    var query: (_ relays: [String], _ filter: NostrFilter) async -> [NostrEvent]
    /// The relays that said OK.
    var publish: (_ event: NostrEvent, _ relays: [String]) async -> [String]
    /// Every relay the account's drafts may be on: read from and deleted on all of them.
    var homes: (_ keypair: Keypair) async -> [String]
    /// Where drafts are saved. Nil means `homes`.
    var saveHomes: ((_ keypair: Keypair) async -> [String])?

    func saveRelays(_ keypair: Keypair) async -> [String] {
        if let saveHomes { return await saveHomes(keypair) }
        return await homes(keypair)
    }

    static let live = DraftRelays(
        query: { await RelayPool.query(relays: $0, filter: $1, timeout: 8, waitForAllRelays: true) },
        publish: { await RelayPool.publish(event: $0, to: $1, timeout: 8) },
        homes: { await DraftHomes.shared.relays(for: $0) },
        saveHomes: { await DraftHomes.shared.saveRelays(for: $0) }
    )

    // MARK: - Reading

    /// The most one relay is asked for at a time, and how many times.
    static let pageSize = 200
    static let maxPages = 25

    /// The newest event of each of the account's drafts, deleted ones included.
    /// Deletes stay on relays as events of their own, so one page can be all
    /// deletes while another relay still shows the draft one of them removed.
    func newestWrappers(for keypair: Keypair) async -> [String: NostrEvent] {
        let homes = await homes(keypair)
        let pages = await withTaskGroup(of: [NostrEvent].self) { group in
            for relay in homes {
                group.addTask { await everyWrapper(on: relay, author: keypair.pubkey) }
            }
            return await group.reduce(into: [NostrEvent]()) { $0 += $1 }
        }
        return Self.newest(pages, author: keypair.pubkey)
    }

    private func everyWrapper(on relay: String, author: String) async -> [NostrEvent] {
        var found: [String: NostrEvent] = [:]
        var until: Int?
        for _ in 0..<Self.maxPages {
            var filter = NostrFilter()
            filter.kinds = [Nip37.kindDraft]
            filter.authors = [author]
            filter.limit = Self.pageSize
            filter.until = until
            let page = await query([relay], filter)
            let new = page.filter { found[$0.id] == nil }
            for event in new { found[event.id] = event }
            // Relays cap a page at their own size, so one under 200 isn't always
            // the last. A page newer than asked for means `until` is ignored.
            guard page.count >= 20, let oldest = page.map(\.createdAt).min(), oldest <= until ?? .max else { break }
            // `until` includes its own second: step past it once it has nothing new.
            until = new.isEmpty ? oldest - 1 : oldest
        }
        return Array(found.values)
    }

    static func newest(_ events: [NostrEvent], author: String) -> [String: NostrEvent] {
        var out: [String: NostrEvent] = [:]
        for event in events where event.kind == Nip37.kindDraft && event.pubkey == author {
            guard let dTag = event.tags.first(where: { $0.count >= 2 && $0[0] == "d" })?[1] else { continue }
            if let known = out[dTag] {
                // Two from the same second: the lower id, which is the one relays keep (NIP-01).
                guard event.createdAt > known.createdAt
                    || (event.createdAt == known.createdAt && event.id < known.id) else { continue }
            }
            out[dTag] = event
        }
        return out
    }

    /// When each of these drafts was last deleted with a NIP-09 request, if it
    /// was. A relay that honors one keeps neither the draft nor the empty copy,
    /// while another may still show the draft.
    func retractions(of dTags: [String], keypair: Keypair) async -> [String: Int] {
        let prefix = "\(Nip37.kindDraft):\(keypair.pubkey):"
        let homes = await homes(keypair)
        // Relays limit how much one request may ask for.
        let requests = await withTaskGroup(of: [NostrEvent].self) { group in
            for start in stride(from: 0, to: dTags.count, by: 50) {
                var filter = NostrFilter()
                filter.kinds = [Nip09.kindDeletion]
                filter.authors = [keypair.pubkey]
                filter.aTags = dTags[start..<min(start + 50, dTags.count)].map { prefix + $0 }
                let asked = filter
                group.addTask { await query(homes, asked) }
            }
            return await group.reduce(into: [NostrEvent]()) { $0 += $1 }
        }
        var out: [String: Int] = [:]
        for event in requests where event.kind == Nip09.kindDeletion && event.pubkey == keypair.pubkey {
            for tag in event.tags where tag.count >= 2 && tag[0] == "a" && tag[1].hasPrefix(prefix) {
                let dTag = String(tag[1].dropFirst(prefix.count))
                out[dTag] = max(out[dTag] ?? 0, event.createdAt)
            }
        }
        return out
    }

    // MARK: - Deleting

    /// NIP-37's delete: a newer event under the same `d` with empty content.
    /// Nothing is encrypted, so a signer app is asked for one thing less, and
    /// every client can read it.
    ///
    /// `retract` adds a NIP-09 request, for relays that drop events on one.
    func delete(_ drafts: [Nip37.Draft.Ref], keypair: Keypair, retract: Bool = false) async {
        var seen = Set<String>()
        let drafts = drafts.filter { seen.insert($0.dTag).inserted }
        guard !drafts.isEmpty else { return }
        let now = NostrClock.now()
        // All of them are written down before the first one is sent, so closing
        // the app can't bring any back.
        let deletes = drafts.map { draft in
            // Newer than the draft even if it was saved this second.
            WaitingDrafts.keep(
                .init(dTag: draft.dTag, kind: draft.kind, draftType: draft.draftType,
                      createdAt: max(now, draft.createdAt + 1), isDelete: true),
                on: .saves, keypair.pubkey
            )
        }
        DraftCopies.remove(drafts.map(\.dTag), keypair.pubkey)
        for entry in deletes { WaitingDrafts.remove(entry.dTag, from: [.edits], keypair.pubkey) }
        for entry in deletes { await send(entry, keypair: keypair) }
        guard retract, let request = try? await Signer.sign(
            keypair: keypair, kind: Nip09.kindDeletion,
            tags: drafts.map { ["a", "\(Nip37.kindDraft):\(keypair.pubkey):\($0.dTag)"] } + [["k", String(Nip37.kindDraft)]],
            // Every version up to the draft's own, but not the empty copy: a
            // relay that keeps it tells apps that don't read these requests.
            content: "", createdAt: (deletes.map(\.createdAt).max() ?? now) - 1
        ) else { return }
        _ = await publish(request, await homes(keypair))
    }
}

/// Which relays an account's drafts live on: its private relays (kind 10013),
/// where NIP-37 puts them, then its write relays. The best-scored relays come
/// last, because earlier versions of this app saved drafts only there.
@MainActor
final class DraftHomes {
    static let shared = DraftHomes()

    nonisolated static let kindPrivateRelays = 10013
    static let cacheSeconds: TimeInterval = 5 * 60

    var writeRelays: (_ pubkey: String) async -> [String] = { await RelayListRepository.shared.getWriteRelays($0) }
    var scoredRelays: (_ pubkey: String) -> [String] = {
        RelayScoreBoard.load(pubkey: $0).map { ComposeViewModel.capWriteRelays($0.scoredRelays.map(\.url)) } ?? []
    }
    /// The account's private relay lists, and whether any relay answered.
    var findPrivateLists: (_ pubkey: String, _ relays: [String]) async -> (events: [NostrEvent], answered: Bool) = {
        var filter = NostrFilter()
        filter.kinds = [kindPrivateRelays]
        filter.authors = [$0]
        filter.limit = 1
        let found = await RelayPool.queryDetailed(relays: $1, filter: filter, timeout: 4, waitForAllRelays: true)
        return (found.events, found.relaysResponded > 0)
    }

    /// Kept a few minutes: opening the list is another request to a signer app.
    private var privateRelays: [String: (relays: [String], at: Date)] = [:]

    func relays(for keypair: Keypair) async -> [String] { await all(for: keypair).homes }

    /// The private relays, for an account that has them: nobody else then sees
    /// that a draft exists. Else its write relays.
    func saveRelays(for keypair: Keypair) async -> [String] { await all(for: keypair).save }

    private func all(for keypair: Keypair) async -> (homes: [String], save: [String]) {
        let write = await writeRelays(keypair.pubkey).filter(RelayUrlValidator.isConnectable)
        let scored = scoredRelays(keypair.pubkey)
        let privates = await privateRelays(for: keypair, lookIn: Self.union(write, scored, RelaySettingsRepository.indexerRelays))
        let homes = Self.union(privates, write, scored)
        guard !homes.isEmpty else {
            let fallback = ["wss://relay.primal.net", "wss://nos.lol"]
            return (fallback, fallback)
        }
        return (homes, [Self.union(privates), Self.union(write), homes].first { !$0.isEmpty } ?? homes)
    }

    private func privateRelays(for keypair: Keypair, lookIn relays: [String]) async -> [String] {
        if let known = privateRelays[keypair.pubkey], Date().timeIntervalSince(known.at) < Self.cacheSeconds {
            return known.relays
        }
        let found = await findPrivateLists(keypair.pubkey, relays)
        let newest = found.events
            .filter { $0.kind == Self.kindPrivateRelays && $0.pubkey == keypair.pubkey }
            .max { $0.createdAt < $1.createdAt }
        guard let newest else {
            if found.answered { privateRelays[keypair.pubkey] = ([], Date()) }
            return []
        }
        var plaintext: String?
        if !newest.content.isEmpty {
            plaintext = try? await Signer.nip44Decrypt(
                keypair: keypair, peerPubkey: keypair.pubkey, payload: newest.content
            )
            // The signer app may only be away: use what is readable, ask again next time.
            guard plaintext != nil else { return Self.parse(newest, plaintext: nil) }
        }
        let relays = Self.parse(newest, plaintext: plaintext)
        privateRelays[keypair.pubkey] = (relays, Date())
        return relays
    }

    /// The encrypted part is a list of `relay` tags in NIP-37. The website
    /// writes `{"relays": [url]}`, and has read a plain list of urls.
    static func parse(_ event: NostrEvent, plaintext: String?) -> [String] {
        var urls = event.tags.filter { $0.count >= 2 && $0[0] == "relay" }.map { $0[1] }
        if let data = plaintext?.data(using: .utf8), let json = try? JSONSerialization.jsonObject(with: data) {
            let list = json as? [Any] ?? (json as? [String: Any])?["relays"] as? [Any] ?? []
            urls = list.compactMap { item in
                if let url = item as? String { return url }
                guard let tag = item as? [String], tag.count >= 2, tag[0] == "relay" else { return nil }
                return tag[1]
            } + urls
        }
        return union(urls)
    }

    private static func union(_ lists: [String]...) -> [String] {
        var seen = Set<String>()
        return lists.joined().compactMap(Nip51Lists.normalize).filter { seen.insert($0).inserted }
    }
}
