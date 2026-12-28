import Foundation

/// In-memory + UserDefaults cache of NIP-65 (kind:10002) read/write relay lists.
///
/// Threads need a pubkey's *read* (inbox) relays to discover replies and to publish replies that
/// will reach that pubkey. Onboarding's outbox builder only keeps write relays for the score board,
/// so this repository handles the inbox axis separately. Falls back to an on-demand indexer query
/// when a pubkey isn't cached.
@MainActor
final class RelayListRepository {
    static let shared = RelayListRepository()

    private struct Entry {
        let read: [String]
        let write: [String]
        /// 0 when this list was saved without a check. It's used until a checked one arrives.
        let updatedAt: Int
        /// The date it was saved with, also when it wasn't checked.
        let savedAt: Int
        var checked: Bool { updatedAt > 0 }
    }

    /// What is saved about a person's kind-10050 list. Without relays, they have none.
    private struct DmEntry {
        var relays: [String] = []
        /// The date of the list. 0 when there is none, or when it was saved without a check.
        var updatedAt = 0
        /// When it was last looked up. Nil when an older version of the app saved it.
        var checkedAt: Int?
    }

    private var cache: [String: Entry] = [:]
    private var inflight: [String: Task<Entry?, Never>] = [:]
    private var dmInflight: [String: Task<Bool, Never>] = [:]
    private var readInflight: [String: Task<Bool, Never>] = [:]

    /// Accounts a lookup found no list for, this session. A list that arrives later
    /// goes into `cache`, which is checked first.
    private var confirmedNoList: Set<String> = []

    private static let indexerRelays = RelayDefaults.indexers

    /// How `lookUpWriteRelays` and `lookUpDmRelays` ask. It counts built-in relays only, also when
    /// the phone has an unchecked list. Replaceable in tests.
    var lookup: OwnEventReader

    private let isOwn: (_ pubkey: String) -> Bool

    init(lookup: OwnEventReader? = nil, isOwn: @escaping (String) -> Bool = { NostrKey.accounts().contains($0) }) {
        self.lookup = lookup ?? OwnEventReader(extra: { _ in [] })
        self.isOwn = isOwn
    }

    // MARK: - Public read API

    func getReadRelays(_ pubkey: String) async -> [String] {
        let entry = await loadEntry(pubkey)
        if let read = entry?.read, !read.isEmpty { return read }
        // Fall back to write relays so that "anyone who follows them" still has a chance of seeing it.
        return entry?.write ?? []
    }

    func getWriteRelays(_ pubkey: String) async -> [String] {
        let entry = await loadEntry(pubkey)
        if let write = entry?.write, !write.isEmpty { return write }
        return entry?.read ?? []
    }

    enum WriteRelayLookup: Equatable {
        case found([String])
        /// Most relays finished, and none has a list.
        case noList
        /// Too few relays finished, so one of the others may have a list.
        case failed
    }

    /// Like `getWriteRelays`, which returns `[]` both for "no list" and "couldn't
    /// look". For callers that must not act on a list they failed to fetch. Never returns a list
    /// that was saved without a check: these relays decide whether "nothing found" is believed.
    func lookUpWriteRelays(_ pubkey: String) async -> WriteRelayLookup {
        func known() -> WriteRelayLookup? {
            guard let entry = cache[pubkey] ?? loadFromDefaults(pubkey), entry.checked else { return nil }
            let relays = entry.write.isEmpty ? entry.read : entry.write
            return relays.isEmpty ? .noList : .found(relays)
        }
        if let known = known() { return known }
        if confirmedNoList.contains(pubkey) { return .noList }
        switch await lookup.read(10002, pubkey) {
        case .found(let event):
            ingest(event, certain: true)
            // A list without usable relays isn't kept.
            return known() ?? .noList
        case .none:
            if let known = known() { return known }
            confirmedNoList.insert(pubkey)
            return .noList
        case .failed:
            return known() ?? .failed
        }
    }

    /// The relays this person reads on, without falling back to those they write to. Looked up again
    /// by the same rules as `lookUpDmRelays`. Nil when that couldn't be done and no list is saved.
    func lookUpReadRelays(_ pubkey: String, checkedSince: Int? = nil) async -> [String]? {
        let now = NostrClock.now(), since = checkedSince ?? now - Self.listIsUsedFor
        func saved() -> Entry? { cache[pubkey] ?? loadFromDefaults(pubkey) }
        if let at = readListCheckedAt(pubkey), at >= since, at <= now { return saved()?.read ?? [] }

        let task = readInflight[pubkey] ?? Task { await fetchReadFromRelays(pubkey) }
        readInflight[pubkey] = task
        let wasAnswered = await task.value
        readInflight[pubkey] = nil
        let entry = saved().flatMap { $0.read.isEmpty && $0.write.isEmpty ? nil : $0 }
        return entry?.read ?? (wasAnswered ? [] : nil)
    }

    /// Raw NIP-65 read/write split with NO cross-fallback between the two axes —
    /// for callers (the DM relay panel / delivery-source resolver) that must
    /// distinguish whether a relay came from a `read` or `write` marker. Fetches
    /// from indexers on cache miss, exactly like `getReadRelays`.
    func readWriteSplit(_ pubkey: String) async -> (read: [String], write: [String]) {
        let entry = await loadEntry(pubkey)
        return (entry?.read ?? [], entry?.write ?? [])
    }

    enum DmRelayLookup: Equatable {
        case found([String])
        /// A relay answered in full, and there is no list, or one without relays.
        case noList
        /// No relay did, and no list is saved.
        case failed
    }

    /// How long a list is used before it's looked up again: people move to other relays.
    static let listIsUsedFor = 6 * 3600

    /// The relays this person gets private messages on (kind 10050). Looks again when that was
    /// last done before `checkedSince`. When it can't, the saved list is used, but not a saved
    /// "no list": there may be one by now.
    func lookUpDmRelays(_ pubkey: String, checkedSince: Int? = nil) async -> DmRelayLookup {
        let now = NostrClock.now(), since = checkedSince ?? now - Self.listIsUsedFor
        func answer() -> DmRelayLookup? {
            loadDmFromDefaults(pubkey).map { $0.relays.isEmpty ? .noList : .found($0.relays) }
        }
        // Not when it's in the future: then the clock was wrong.
        if let at = loadDmFromDefaults(pubkey)?.checkedAt, at >= since, at <= now, let known = answer() { return known }

        let task = dmInflight[pubkey] ?? Task { await fetchDmFromRelays(pubkey) }
        dmInflight[pubkey] = task
        let wasAnswered = await task.value
        dmInflight[pubkey] = nil
        let known = answer() ?? .failed
        return known == .noList && !wasAnswered ? .failed : known
    }

    /// `lookUpDmRelays` as a list: `[]` when there is none, `nil` when it couldn't be looked up.
    func getDmRelays(_ pubkey: String) async -> [String]? {
        switch await lookUpDmRelays(pubkey) {
        case .found(let relays): return relays
        case .noList: return []
        case .failed: return nil
        }
    }

    /// Synchronous lookup against the in-memory + UserDefaults cache only. Returns nil on miss.
    func cachedReadRelays(_ pubkey: String) -> [String]? {
        if let entry = cache[pubkey] {
            if !entry.read.isEmpty { return entry.read }
            return entry.write.isEmpty ? nil : entry.write
        }
        if let entry = loadFromDefaults(pubkey) {
            cache[pubkey] = entry
            if !entry.read.isEmpty { return entry.read }
            return entry.write.isEmpty ? nil : entry.write
        }
        return nil
    }

    /// Synchronous strict NIP-65 `write`-relay lookup against the in-memory +
    /// UserDefaults cache only (no network, no read-relay fallback). Returns `nil`
    /// on a cold cache miss, or the cached write list (which may be empty if the
    /// author only declared read relays).
    func cachedStrictWriteRelays(_ pubkey: String) -> [String]? {
        if let entry = cache[pubkey] {
            return entry.write
        }
        if let entry = loadFromDefaults(pubkey) {
            cache[pubkey] = entry
            return entry.write
        }
        return nil
    }

    /// What is saved about a person's kind-10050 list, however old: `nil` when never looked up, `[]`
    /// for no list. Used to paint the conversation relay panel before the lookup is done.
    func cachedDmRelays(_ pubkey: String) -> [String]? { loadDmFromDefaults(pubkey)?.relays }

    /// The date of a list that was saved without a check, or nil.
    func uncheckedDate(_ pubkey: String) -> Int? {
        guard let entry = cache[pubkey] ?? loadFromDefaults(pubkey), !entry.checked else { return nil }
        return entry.savedAt
    }

    // MARK: - Ingest

    /// Update the cache from a kind:10002 event, if its signature is valid. Newer `createdAt` wins.
    /// Confirmed-decommissioned relays are dropped at this point (issue #1)
    /// so neither routing nor a later republish can pick them up.
    ///
    /// `certain` when the event comes from `OwnEventReader`, or was signed here: only that may
    /// replace an own account's unchecked list with an older one.
    @discardableResult
    func ingest(
        _ event: NostrEvent, certain: Bool = false, decommissioned: Set<String> = RelayDefaults.decommissioned
    ) -> Bool {
        guard event.kind == 10002 else { return false }
        if let existing = cache[event.pubkey] ?? loadFromDefaults(event.pubkey) {
            if event.createdAt <= existing.updatedAt { return false }
            if !certain, !existing.checked, event.createdAt < existing.savedAt, isOwn(event.pubkey) { return false }
        }
        guard event.hasValidSignature() else { return false }

        var read: [String] = []
        var write: [String] = []
        for tag in event.tags {
            guard tag.count >= 2, tag[0] == "r" else { continue }
            guard let url = RelayUrlValidator.canonicalize(tag[1]),
                  !RelayDecommission.isDecommissioned(url, in: decommissioned) else { continue }
            if tag.count == 2 {
                read.append(url); write.append(url)
            } else {
                switch tag[2] {
                case "read": read.append(url)
                case "write": write.append(url)
                default: read.append(url); write.append(url)
                }
            }
        }

        let entry = Entry(read: read, write: write, updatedAt: event.createdAt, savedAt: event.createdAt)
        cache[event.pubkey] = entry
        saveToDefaults(event.pubkey, entry)
        return true
    }

    // MARK: - Private

    private func loadEntry(_ pubkey: String) async -> Entry? {
        if let entry = cache[pubkey] { return entry }
        if let entry = loadFromDefaults(pubkey) {
            cache[pubkey] = entry
            return entry
        }
        if let task = inflight[pubkey] { return await task.value }

        let task = Task<Entry?, Never> { [weak self] in
            await self?.fetchFromRelays(pubkey)
        }
        inflight[pubkey] = task
        let result = await task.value
        inflight[pubkey] = nil
        return result
    }

    private func fetchFromRelays(_ pubkey: String) async -> Entry? {
        let events = await RelayPool.query(
            relays: Self.indexerRelays,
            filter: NostrFilter(kinds: [10002], authors: [pubkey], limit: 1),
            timeout: 5
        )
        guard let best = CheckedEvents.newest(events, kind: 10002, by: pubkey) else { return nil }
        ingest(best)
        return cache[pubkey]
    }

    // MARK: - DM relay ingest + fetch

    /// Saves a kind-10050 event, just received, if its signature is valid. Newer `createdAt` wins.
    @discardableResult
    func ingestDm(_ event: NostrEvent) -> Bool {
        guard event.kind == Nip51Lists.kindDmRelays, event.hasValidSignature() else { return false }
        var saved = loadDmFromDefaults(event.pubkey) ?? DmEntry()
        let isNewer = event.createdAt > saved.updatedAt
        if isNewer {
            saved.relays = RelayDecommission.prune(urls: Nip51Lists.parseRelaySetList(event))
            saved.updatedAt = event.createdAt
        }
        saved.checkedAt = NostrClock.now()
        saveDmToDefaults(event.pubkey, saved)
        return isNewer
    }

    private enum ListAnswer {
        case list(NostrEvent)
        case none
        /// No relay answered in full.
        case failed
    }

    /// A person's newest list of this kind, for sending to them.
    private func fetchList(_ kind: Int, of pubkey: String) async -> ListAnswer {
        let read = await lookup.reader.read(
            [pubkey], prefix: "their-relays",
            filters: [NostrFilter(kinds: [kind], authors: [pubkey], limit: OwnEventReader.versions)],
            relays: PlannerRelays(own: lookup.counted, extra: []),
            limit: min(lookup.limit, Self.lookupLimit),
            item: { $0.kind == kind && $0.pubkey == pubkey ? pubkey : nil }
        )[pubkey] ?? RelayItemRead()
        // A genuine list counts, whichever relay sent it.
        if let newest = CheckedEvents.newest(read.events, kind: kind, by: pubkey) { return .list(newest) }
        return read.finished.isEmpty || read.sentBad ? .failed : .none
    }

    /// False when no relay answered in full. Then nothing is saved.
    private func fetchDmFromRelays(_ pubkey: String) async -> Bool {
        switch await fetchList(Nip51Lists.kindDmRelays, of: pubkey) {
        case .list(let newest): ingestDm(newest)
        case .none:
            // A saved list stays: only another list replaces one.
            var saved = loadDmFromDefaults(pubkey) ?? DmEntry()
            saved.checkedAt = NostrClock.now()
            saveDmToDefaults(pubkey, saved)
        case .failed: return false
        }
        return true
    }

    /// The same for the ordinary list.
    private func fetchReadFromRelays(_ pubkey: String) async -> Bool {
        switch await fetchList(10002, of: pubkey) {
        case .list(let newest): ingest(newest)
        case .none: break
        case .failed: return false
        }
        var saved = UserDefaults.standard.dictionary(forKey: "relaylist_\(pubkey)") ?? [:]
        saved["c"] = NostrClock.now()
        UserDefaults.standard.set(saved, forKey: "relaylist_\(pubkey)")
        return true
    }

    /// The member waits for it when sending.
    private static let lookupLimit: TimeInterval = 6

    // MARK: - Persistence

    private func saveToDefaults(_ pubkey: String, _ entry: Entry) {
        var dict: [String: Any] = [
            "r": entry.read,
            "w": entry.write,
            "t": entry.updatedAt,
            "checked": true
        ]
        // A list that comes in by itself isn't a lookup: a relay may send an old one.
        dict["c"] = readListCheckedAt(pubkey)
        UserDefaults.standard.set(dict, forKey: "relaylist_\(pubkey)")
    }

    /// When the ordinary list was last looked up for sending. Nil when it never was.
    private func readListCheckedAt(_ pubkey: String) -> Int? {
        UserDefaults.standard.dictionary(forKey: "relaylist_\(pubkey)")?["c"] as? Int
    }

    private func loadFromDefaults(_ pubkey: String) -> Entry? {
        guard let dict = UserDefaults.standard.dictionary(forKey: "relaylist_\(pubkey)") else { return nil }
        // Prune on read too: an entry persisted by an older build predates the set.
        let read = RelayDecommission.prune(urls: dict["r"] as? [String] ?? [])
        let write = RelayDecommission.prune(urls: dict["w"] as? [String] ?? [])
        let savedAt = dict["t"] as? Int ?? 0
        guard !read.isEmpty || !write.isEmpty else { return nil }
        return Entry(read: read, write: write, updatedAt: dict["checked"] as? Bool == true ? savedAt : 0, savedAt: savedAt)
    }

    private func saveDmToDefaults(_ pubkey: String, _ entry: DmEntry) {
        var dict: [String: Any] = ["relays": entry.relays, "t": entry.updatedAt]
        dict["c"] = entry.checkedAt
        UserDefaults.standard.set(dict, forKey: "peer_dm_relays_\(pubkey)")
    }

    private func loadDmFromDefaults(_ pubkey: String) -> DmEntry? {
        guard let dict = UserDefaults.standard.dictionary(forKey: "peer_dm_relays_\(pubkey)") else { return nil }
        let checkedAt = dict["c"] as? Int
        return DmEntry(
            relays: RelayDecommission.prune(urls: dict["relays"] as? [String] ?? []),
            // Older versions didn't check the list, and dated "no list" when they looked.
            updatedAt: checkedAt == nil ? 0 : dict["t"] as? Int ?? 0,
            checkedAt: checkedAt
        )
    }
}
