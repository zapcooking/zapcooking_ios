import Foundation
import Observation

/// Single source of truth for the four user-managed relay lists:
///
///   - `generalRelays` (kind 10002, NIP-65 read/write list)
///   - `dmRelays`      (kind 10050, NIP-17 inbox relays)
///   - `searchRelays`  (kind 10007, NIP-51 search relays)
///   - `blockedRelays` (kind 10006, NIP-51 blocked relays)
///
/// Local source of truth is UserDefaults (per-pubkey). Every mutating operation:
///   1. updates in-memory state,
///   2. writes the new state to UserDefaults,
///   3. signs the matching event and publishes it via `RelayPool.publish` to the
///      user's top write relays + a small indexer fallback set.
///
/// `bootstrap(keypair:)` queries those targets for the latest events of each kind
/// and merges them in (newer `createdAt` wins per-list).
///
/// Kind 10002 events (general list) are also fed into `RelayListRepository` so the
/// existing inbox-relay lookups (threads, replies, extended network) stay coherent.
///
/// Every list that can be re-signed from here is pruned against
/// `RelayDefaults.decommissioned` on ingest and on hydration (issue #1), so a
/// confirmed-dead relay that arrived from another client or an older build is
/// never carried into a publish. `addGeneralRelay` / `addDmRelay` are the
/// user's own typed intent and are deliberately not pruned.
@Observable
@MainActor
final class RelaySettingsRepository {
    static let shared = RelaySettingsRepository()

    private(set) var generalRelays: [GeneralRelay] = []
    private(set) var dmRelays: [String] = []
    private(set) var searchRelays: [String] = []
    private(set) var blockedRelays: [String] = []

    /// The last change wasn't saved: the member's published list couldn't be read, so signing
    /// this phone's copy could have replaced it. For the relay settings screen.
    private(set) var changeFailures = 0
    /// Changes waiting for that list.
    private(set) var waitingChanges = 0

    @ObservationIgnored private var loadedFor: String?
    /// The dates of the lists here. 0 when a list isn't known to be a checked one (`CheckedMark`).
    @ObservationIgnored private var generalUpdatedAt: Int = 0
    @ObservationIgnored private var dmUpdatedAt: Int = 0
    @ObservationIgnored private var searchUpdatedAt: Int = 0
    @ObservationIgnored private var blockedUpdatedAt: Int = 0
    /// Lists that certainly aren't published, this session.
    @ObservationIgnored private var notPublished: Set<Int> = []
    @ObservationIgnored private let published: OwnEventReader

    private let send: @Sendable (_ event: NostrEvent, _ relays: [String]) async -> Void

    init(
        published: OwnEventReader? = nil,
        send: @escaping @Sendable (NostrEvent, [String]) async -> Void = { _ = await RelayPool.publish(event: $0, to: $1, timeout: 6) }
    ) {
        self.published = published ?? OwnEventReader()
        self.send = send
    }

    /// Indexer fallback set for *publishing* list metadata. Mirrors Android's
    /// `DEFAULT_INDEXER_RELAYS` so cross-client visibility matches.
    static let indexerRelays = RelayDefaults.onboarding

    // MARK: - Lifecycle

    /// Idempotent — returns immediately once UserDefaults hydration has run for this pubkey.
    /// Callers that need the disk-cached `dmRelays` etc. should `await` this before reading.
    func ensureLoaded(pubkey: String) {
        if loadedFor == pubkey { return }
        loadFromDefaults(pubkey: pubkey)
        loadedFor = pubkey
    }

    /// Force-refresh all relay lists from the network, ignoring local timestamps, except that
    /// an older inbox list never replaces the one here.
    /// Use when the user updated their lists in another client and wants to pull them in.
    func syncFromNetwork(keypair: Keypair) async {
        await bootstrap(keypair: keypair, sync: true)
    }

    /// Hydrate from UserDefaults for the given pubkey, then async-merge from relays.
    func bootstrap(keypair: Keypair, sync: Bool = false) async {
        // The settings are shared, so an account that isn't active any more must not load its own.
        guard RelayLogins.shared.isActive(keypair.pubkey),
              await fetchLists(pubkey: keypair.pubkey, sync: sync) else { return }

        await checkSavedLists(keypair.pubkey)
        guard loadedFor == keypair.pubkey else { return }

        // Give the account a private message inbox if it has none, or move it off the one
        // that shut down.
        InboxMover.shared.start(keypair)

        // Issue #1 Part B: once per account per version of the decommissioned
        // set, republish the kind-10002 without confirmed-dead relays. Runs
        // after the merge above so it acts on the freshest list we know of;
        // does its own connectivity-gated fetch before touching anything.
        await RelayListRepair.shared.runIfNeeded(keypair: keypair)
    }

    /// False when another account's settings were loaded meanwhile. Nothing is changed then.
    func fetchLists(
        pubkey: String, sync: Bool,
        query: (_ relays: [String], NostrFilter) async -> [NostrEvent] = {
            await RelayPool.query(relays: $0, filter: $1, timeout: 8)
        }
    ) async -> Bool {
        ensureLoaded(pubkey: pubkey)

        let events = await query(
            topWriteRelays(pubkey: pubkey) + Self.indexerRelays,
            NostrFilter(
                kinds: [
                    Nip51Lists.kindRelayList,
                    Nip51Lists.kindDmRelays,
                    Nip51Lists.kindSearchRelays,
                    Nip51Lists.kindBlockedRelays
                ],
                authors: [pubkey],
                limit: 16
            )
        )
        guard loadedFor == pubkey else { return false }

        for kind in Self.kinds {
            if let event = CheckedEvents.newest(events, kind: kind, by: pubkey),
               CheckedMark.quickReadMayUse(event, saved: savedDate(kind, pubkey)) { ingest(event, again: sync) }
        }
        return true
    }

    /// At the start: replaces the lists an older version saved without a check. What can't be read
    /// stays in use until the next start or the next change.
    func checkSavedLists(_ pubkey: String) async {
        let unchecked = Self.kinds.filter { date(of: $0) == 0 && savedDate($0, pubkey) > 0 }
        guard loadedFor == pubkey, !unchecked.isEmpty else { return }
        let saved = Dictionary(uniqueKeysWithValues: unchecked.map { ($0, savedDate($0, pubkey)) })
        let answers = await RelayRequest.$account.withValue(pubkey) { await published.read(unchecked, pubkey, saved: saved) }
        guard loadedFor == pubkey else { return }
        for kind in unchecked where date(of: kind) == 0 {
            switch answers[kind] {
            case .found(let event): ingest(event)
            // Nothing is published for certain, so the next change can sign what's here.
            case .none?: notPublished.insert(kind)
            case .failed, nil: break
            }
        }
    }

    private static let kinds = [
        Nip51Lists.kindRelayList, Nip51Lists.kindDmRelays, Nip51Lists.kindSearchRelays, Nip51Lists.kindBlockedRelays
    ]

    /// The date a list was saved with, also when it wasn't checked.
    private func savedDate(_ kind: Int, _ pubkey: String) -> Int {
        let key = switch kind {
        case Nip51Lists.kindRelayList:    generalTsKey(pubkey)
        case Nip51Lists.kindDmRelays:     dmTsKey(pubkey)
        case Nip51Lists.kindSearchRelays: searchTsKey(pubkey)
        default:                          blockedTsKey(pubkey)
        }
        let saved = UserDefaults.standard.integer(forKey: key)
        guard kind == Nip51Lists.kindRelayList else { return saved }
        return max(saved, RelayListRepository.shared.uncheckedDate(pubkey) ?? 0)
    }

    /// `event` has to be checked, or signed here.
    private func ingest(_ event: NostrEvent, again: Bool = false) {
        switch event.kind {
        case Nip51Lists.kindRelayList:    ingestGeneralEvent(event, persist: true, again: again)
        case Nip51Lists.kindDmRelays:     ingestDmEvent(event, persist: true, again: again)
        case Nip51Lists.kindSearchRelays: ingestSearchEvent(event, persist: true, again: again)
        case Nip51Lists.kindBlockedRelays: ingestBlockedEvent(event, persist: true, again: again)
        default: break
        }
    }

    // MARK: - Changes

    private func date(of kind: Int) -> Int {
        switch kind {
        case Nip51Lists.kindRelayList:    generalUpdatedAt
        case Nip51Lists.kindDmRelays:     dmUpdatedAt
        case Nip51Lists.kindSearchRelays: searchUpdatedAt
        default:                          blockedUpdatedAt
        }
    }

    /// Makes a change that signs the whole list. Without a checked list here, the published one is
    /// read first. If that fails nothing changes, and `changeFailures` goes up.
    private func change(_ kind: Int, _ keypair: Keypair, _ apply: @escaping () -> Void) {
        // Without a key nothing is signed.
        guard Signer.canSign(keypair) else { return apply() }
        guard date(of: kind) < .max else {
            changeFailures += 1
            return
        }
        guard date(of: kind) == 0, !notPublished.contains(kind) else { return apply() }
        let pubkey = keypair.pubkey
        waitingChanges += 1
        Task {
            defer { waitingChanges -= 1 }
            let answer = await RelayRequest.$account.withValue(pubkey) { await published.read(kind, pubkey) }
            guard loadedFor == pubkey else { return }
            switch answer {
            case .found(let event): ingest(event)
            case .none: notPublished.insert(kind)
            case .failed:
                changeFailures += 1
                return
            }
            apply()
        }
    }

    // MARK: - General relays (kind 10002)

    func addGeneralRelay(_ url: String, read: Bool = true, write: Bool = true, auth: Bool = false, keypair: Keypair) {
        guard let n = Nip51Lists.normalize(url) else { return }
        change(Nip51Lists.kindRelayList, keypair) { [self] in
            guard !generalRelays.contains(where: { $0.url == n }) else { return }
            generalRelays.append(GeneralRelay(url: n, read: read, write: write, auth: auth))
            saveGeneral(pubkey: keypair.pubkey)
            publishGeneral(keypair: keypair)
        }
    }

    func removeGeneralRelay(_ url: String, keypair: Keypair) {
        guard let n = Nip51Lists.normalize(url) else { return }
        change(Nip51Lists.kindRelayList, keypair) { [self] in
            guard let idx = generalRelays.firstIndex(where: { $0.url == n }) else { return }
            generalRelays.remove(at: idx)
            saveGeneral(pubkey: keypair.pubkey)
            publishGeneral(keypair: keypair)
        }
    }

    func toggleGeneralRead(_ url: String, keypair: Keypair) {
        guard let n = Nip51Lists.normalize(url), let shown = generalRelays.first(where: { $0.url == n })?.read else { return }
        change(Nip51Lists.kindRelayList, keypair) { [self] in
            // The list can have changed since the member saw it.
            guard let idx = generalRelays.firstIndex(where: { $0.url == n }), generalRelays[idx].read == shown else { return }
            generalRelays[idx].read.toggle()
            saveGeneral(pubkey: keypair.pubkey)
            publishGeneral(keypair: keypair)
        }
    }

    func toggleGeneralWrite(_ url: String, keypair: Keypair) {
        guard let n = Nip51Lists.normalize(url), let shown = generalRelays.first(where: { $0.url == n })?.write else { return }
        change(Nip51Lists.kindRelayList, keypair) { [self] in
            guard let idx = generalRelays.firstIndex(where: { $0.url == n }), generalRelays[idx].write == shown else { return }
            generalRelays[idx].write.toggle()
            saveGeneral(pubkey: keypair.pubkey)
            publishGeneral(keypair: keypair)
        }
    }

    /// Toggle the per-relay AUTH flag. Local-only setting (controls whether `RelayPool`
    /// auto-signs NIP-42 challenges); not encoded in the published kind 10002 event.
    func toggleGeneralAuth(_ url: String) {
        guard let n = Nip51Lists.normalize(url) else { return }
        guard let idx = generalRelays.firstIndex(where: { $0.url == n }) else { return }
        generalRelays[idx].auth.toggle()
        if let pubkey = loadedFor {
            saveGeneral(pubkey: pubkey)
        }
    }

    /// Enable AUTH for `url`, adding it as a read+write General relay if missing.
    /// Used by the AUTH approval sheet.
    func approveAuth(_ url: String, keypair: Keypair) {
        guard let n = Nip51Lists.normalize(url) else { return }
        if let idx = generalRelays.firstIndex(where: { $0.url == n }) {
            generalRelays[idx].auth = true
            saveGeneral(pubkey: keypair.pubkey)
        } else {
            addGeneralRelay(n, auth: true, keypair: keypair)
        }
    }

    /// Synchronous lookup. Returns true if the relay is in the General list with auth=true.
    func isAuthApproved(_ url: String) -> Bool {
        guard let n = Nip51Lists.normalize(url) else { return false }
        return generalRelays.first(where: { $0.url == n })?.auth == true
    }

    /// Thread-safe lookup via UserDefaults — callable from any actor (RelayPool's
    /// socket loops are not main-isolated). Reads the same per-pubkey persisted blob
    /// that `loadFromDefaults` uses, so it always reflects the latest committed state.
    nonisolated static func isAuthApproved(_ url: String, pubkey: String) -> Bool {
        guard let n = Nip51Lists.normalize(url) else { return false }
        let key = "relay_settings_general_\(pubkey)"
        guard let data = UserDefaults.standard.data(forKey: key),
              let decoded = try? JSONDecoder().decode([GeneralRelay].self, from: data) else { return false }
        return decoded.first(where: { $0.url == n })?.auth == true
    }

    func broadcastGeneral(keypair: Keypair) {
        change(Nip51Lists.kindRelayList, keypair) { [self] in publishGeneral(keypair: keypair) }
    }

    /// Relays this account's list metadata is published to: top write relays
    /// plus the indexer fallback set. Exposed for `RelayListRepair`, which
    /// must fetch from and publish to exactly the same targets.
    func publishTargets(pubkey: String) -> [String] {
        Array(Set(topWriteRelays(pubkey: pubkey) + Self.indexerRelays))
    }

    /// Adopt a kind-10002 that `RelayListRepair` just published, so in-memory
    /// state, UserDefaults, and `RelayListRepository` match what is live.
    /// The event is strictly newer than `generalUpdatedAt`, so the ingest
    /// timestamp guard admits it.
    func ingestRepublishedRelayList(_ event: NostrEvent) {
        // The account can switch while the repair is sent.
        guard event.pubkey == loadedFor else { return }
        ingestGeneralEvent(event, persist: true)
    }

    // MARK: - Lazarus data recovery

    /// This device's copy of one of the user's relay lists (kind 10002 /
    /// 10050 / 10006), rebuilt as the tags this repository publishes, with
    /// the `created_at` it came from. Lazarus re-reads it before a restore
    /// signs and uses the kind 10002 copy as the relay list to scan. Nil when
    /// nothing is held for `pubkey`. `createdAt` is 0 for a list that wasn't checked.
    func ownListSnapshot(kind: Int, pubkey: String) -> (tags: [[String]], createdAt: Int)? {
        guard loadedFor == pubkey else { return nil }
        switch kind {
        case Nip51Lists.kindRelayList:
            guard generalUpdatedAt > 0 || !generalRelays.isEmpty else { return nil }
            return (Nip51Lists.buildGeneralRelayTags(generalRelays), generalUpdatedAt)
        case Nip51Lists.kindDmRelays:
            guard dmUpdatedAt > 0 || !dmRelays.isEmpty else { return nil }
            return (Nip51Lists.buildRelaySetListTags(dmRelays), dmUpdatedAt)
        case Nip51Lists.kindBlockedRelays:
            guard blockedUpdatedAt > 0 || !blockedRelays.isEmpty else { return nil }
            return (Nip51Lists.buildRelaySetListTags(blockedRelays), blockedUpdatedAt)
        default:
            return nil
        }
    }

    /// Adopt a relay list Lazarus data recovery just republished, the same
    /// way a fetched one merges (newer `created_at` wins), so the next edit
    /// here builds on the restored list instead of the clobbered one.
    func ingestRecoveredList(_ event: NostrEvent) {
        guard event.pubkey == loadedFor else { return }
        ingest(event)
    }

    // MARK: - DM relays (kind 10050)

    /// The member removed every inbox in a version that didn't check lists, and no checked list
    /// has arrived since.
    func dmListWasEmptied(pubkey: String) -> Bool {
        loadedFor == pubkey && UserDefaults.standard.bool(forKey: dmEmptiedKey(pubkey))
    }

    /// Use a published list, unless this app already has a newer one.
    func adoptDmList(_ event: NostrEvent) {
        guard event.pubkey == loadedFor else { return }
        ingestDmEvent(event, persist: true)
    }

    /// Read private messages from `url` without publishing a list, so any published one wins.
    func useDmRelayHere(_ url: String, pubkey: String) {
        guard pubkey == loadedFor, dmRelays.isEmpty else { return }
        dmRelays = [url]
        saveDm(pubkey: pubkey)
    }

    func addDmRelay(_ url: String, keypair: Keypair) {
        guard let n = Nip51Lists.normalize(url) else { return }
        ensureLoaded(pubkey: keypair.pubkey)
        change(Nip51Lists.kindDmRelays, keypair) { [self] in
            guard !dmRelays.contains(n) else { return }
            dmRelays.append(n)
            saveDm(pubkey: keypair.pubkey)
            publishDm(keypair: keypair)
        }
    }

    func removeDmRelay(_ url: String, keypair: Keypair) {
        guard let n = Nip51Lists.normalize(url) else { return }
        ensureLoaded(pubkey: keypair.pubkey)
        change(Nip51Lists.kindDmRelays, keypair) { [self] in
            guard let idx = dmRelays.firstIndex(of: n) else { return }
            dmRelays.remove(at: idx)
            saveDm(pubkey: keypair.pubkey)
            publishDm(keypair: keypair)
        }
    }

    func broadcastDm(keypair: Keypair) {
        ensureLoaded(pubkey: keypair.pubkey)
        change(Nip51Lists.kindDmRelays, keypair) { [self] in publishDm(keypair: keypair) }
    }

    // MARK: - Search relays (kind 10007)

    func addSearchRelay(_ url: String, keypair: Keypair) {
        guard let n = Nip51Lists.normalize(url) else { return }
        change(Nip51Lists.kindSearchRelays, keypair) { [self] in
            guard !searchRelays.contains(n) else { return }
            searchRelays.append(n)
            saveSearch(pubkey: keypair.pubkey)
            publishSearch(keypair: keypair)
        }
    }

    func removeSearchRelay(_ url: String, keypair: Keypair) {
        guard let n = Nip51Lists.normalize(url) else { return }
        change(Nip51Lists.kindSearchRelays, keypair) { [self] in
            guard let idx = searchRelays.firstIndex(of: n) else { return }
            searchRelays.remove(at: idx)
            saveSearch(pubkey: keypair.pubkey)
            publishSearch(keypair: keypair)
        }
    }

    func broadcastSearch(keypair: Keypair) {
        change(Nip51Lists.kindSearchRelays, keypair) { [self] in publishSearch(keypair: keypair) }
    }

    // MARK: - Blocked relays (kind 10006)

    func addBlockedRelay(_ url: String, keypair: Keypair) {
        guard let n = Nip51Lists.normalize(url) else { return }
        change(Nip51Lists.kindBlockedRelays, keypair) { [self] in
            guard !blockedRelays.contains(n) else { return }
            blockedRelays.append(n)
            saveBlocked(pubkey: keypair.pubkey)
            publishBlocked(keypair: keypair)
        }
    }

    func removeBlockedRelay(_ url: String, keypair: Keypair) {
        guard let n = Nip51Lists.normalize(url) else { return }
        change(Nip51Lists.kindBlockedRelays, keypair) { [self] in
            guard let idx = blockedRelays.firstIndex(of: n) else { return }
            blockedRelays.remove(at: idx)
            saveBlocked(pubkey: keypair.pubkey)
            publishBlocked(keypair: keypair)
        }
    }

    func broadcastBlocked(keypair: Keypair) {
        change(Nip51Lists.kindBlockedRelays, keypair) { [self] in publishBlocked(keypair: keypair) }
    }

    // MARK: - Ingest

    private func ingestGeneralEvent(_ event: NostrEvent, persist: Bool, again: Bool = false) {
        guard event.kind == Nip51Lists.kindRelayList else { return }
        if event.createdAt <= generalUpdatedAt, !again { return }
        let parsed = RelayDecommission.prune(Nip51Lists.parseGeneralRelayList(event))
        let prevAuth = Dictionary(uniqueKeysWithValues: generalRelays.map { ($0.url, $0.auth) })
        generalRelays = parsed.map { r in
            var copy = r
            copy.auth = prevAuth[r.url] ?? false
            return copy
        }
        if generalUpdatedAt == 0 { CheckedMark.keepOld(generalKey(event.pubkey)) }
        generalUpdatedAt = event.createdAt
        if persist { saveGeneral(pubkey: event.pubkey) }
        // Bridge into the existing inbox-relay cache.
        RelayListRepository.shared.ingest(event, certain: true)
    }

    /// `again`: also take the list this app already has. For the other lists that includes an
    /// older one, which the member asked for. Never here: `InboxMover` goes
    /// by this date to see that relays only have an old list.
    private func ingestDmEvent(_ event: NostrEvent, persist: Bool, again: Bool = false) {
        guard event.kind == Nip51Lists.kindDmRelays else { return }
        if event.createdAt < dmUpdatedAt || (event.createdAt == dmUpdatedAt && !again) { return }
        dmRelays = RelayDecommission.prune(urls: Nip51Lists.parseRelaySetList(event))
        if dmUpdatedAt == 0 { CheckedMark.keepOld(dmKey(event.pubkey)) }
        dmUpdatedAt = event.createdAt
        if persist { saveDm(pubkey: event.pubkey) }
    }

    private func ingestSearchEvent(_ event: NostrEvent, persist: Bool, again: Bool = false) {
        guard event.kind == Nip51Lists.kindSearchRelays else { return }
        if event.createdAt <= searchUpdatedAt, !again { return }
        searchRelays = Nip51Lists.parseRelaySetList(event)
        if searchUpdatedAt == 0 { CheckedMark.keepOld(searchKey(event.pubkey)) }
        searchUpdatedAt = event.createdAt
        if persist { saveSearch(pubkey: event.pubkey) }
    }

    private func ingestBlockedEvent(_ event: NostrEvent, persist: Bool, again: Bool = false) {
        guard event.kind == Nip51Lists.kindBlockedRelays else { return }
        if event.createdAt <= blockedUpdatedAt, !again { return }
        blockedRelays = Nip51Lists.parseRelaySetList(event)
        if blockedUpdatedAt == 0 { CheckedMark.keepOld(blockedKey(event.pubkey)) }
        blockedUpdatedAt = event.createdAt
        if persist { saveBlocked(pubkey: event.pubkey) }
    }

    // MARK: - Persistence

    private func loadFromDefaults(pubkey: String) {
        let d = UserDefaults.standard
        if let data = d.data(forKey: generalKey(pubkey)),
           let decoded = try? JSONDecoder().decode([GeneralRelay].self, from: data) {
            generalRelays = RelayDecommission.prune(decoded)
        } else { generalRelays = [] }
        // Lists saved by versions that didn't check them have no known date.
        func checked(_ kind: Int, _ key: String) -> Int { CheckedMark.date(kind, pubkey, saved: d.integer(forKey: key)) }
        notPublished = []
        generalUpdatedAt = checked(Nip51Lists.kindRelayList, generalTsKey(pubkey))

        dmRelays = RelayDecommission.prune(urls: d.stringArray(forKey: dmKey(pubkey)) ?? [])
        dmUpdatedAt = checked(Nip51Lists.kindDmRelays, dmTsKey(pubkey))
        // A date beside an empty list was the only sign that the member removed every inbox.
        // Kept by itself, since that date won't count any more.
        if dmUpdatedAt == 0, dmRelays.isEmpty, d.integer(forKey: dmTsKey(pubkey)) > 0,
           (d.stringArray(forKey: dmKey(pubkey)) ?? []).isEmpty {
            d.set(true, forKey: dmEmptiedKey(pubkey))
        }

        searchRelays = d.stringArray(forKey: searchKey(pubkey)) ?? []
        searchUpdatedAt = checked(Nip51Lists.kindSearchRelays, searchTsKey(pubkey))

        blockedRelays = d.stringArray(forKey: blockedKey(pubkey)) ?? []
        blockedUpdatedAt = checked(Nip51Lists.kindBlockedRelays, blockedTsKey(pubkey))
    }

    private func saveGeneral(pubkey: String) {
        let d = UserDefaults.standard
        if let data = try? JSONEncoder().encode(generalRelays) {
            d.set(data, forKey: generalKey(pubkey))
        }
        saveDate(Nip51Lists.kindRelayList, pubkey, generalTsKey(pubkey), generalUpdatedAt)
    }
    private func saveDm(pubkey: String) {
        UserDefaults.standard.set(dmRelays, forKey: dmKey(pubkey))
        saveDate(Nip51Lists.kindDmRelays, pubkey, dmTsKey(pubkey), dmUpdatedAt)
        if dmUpdatedAt > 0 || !dmRelays.isEmpty { UserDefaults.standard.removeObject(forKey: dmEmptiedKey(pubkey)) }
    }
    private func saveSearch(pubkey: String) {
        UserDefaults.standard.set(searchRelays, forKey: searchKey(pubkey))
        saveDate(Nip51Lists.kindSearchRelays, pubkey, searchTsKey(pubkey), searchUpdatedAt)
    }
    private func saveBlocked(pubkey: String) {
        UserDefaults.standard.set(blockedRelays, forKey: blockedKey(pubkey))
        saveDate(Nip51Lists.kindBlockedRelays, pubkey, blockedTsKey(pubkey), blockedUpdatedAt)
    }

    /// Without a checked list there's no new date, and the old one is still needed (`savedDate`).
    private func saveDate(_ kind: Int, _ pubkey: String, _ key: String, _ date: Int) {
        guard date > 0 else { return }
        UserDefaults.standard.set(date, forKey: key)
        CheckedMark.set(kind, pubkey, date: date)
    }

    private func generalKey(_ pubkey: String) -> String   { "relay_settings_general_\(pubkey)" }
    private func generalTsKey(_ pubkey: String) -> String { "relay_settings_general_ts_\(pubkey)" }
    private func dmKey(_ pubkey: String) -> String        { "relay_settings_dm_\(pubkey)" }
    private func dmTsKey(_ pubkey: String) -> String      { "relay_settings_dm_ts_\(pubkey)" }
    private func dmEmptiedKey(_ pubkey: String) -> String { "relay_settings_dm_emptied_\(pubkey)" }
    private func searchKey(_ pubkey: String) -> String    { "relay_settings_search_\(pubkey)" }
    private func searchTsKey(_ pubkey: String) -> String  { "relay_settings_search_ts_\(pubkey)" }
    private func blockedKey(_ pubkey: String) -> String   { "relay_settings_blocked_\(pubkey)" }
    private func blockedTsKey(_ pubkey: String) -> String { "relay_settings_blocked_ts_\(pubkey)" }

    // MARK: - Publish

    private func publishGeneral(keypair: Keypair) {
        guard Signer.canSign(keypair) else { return }
        guard let next = CheckedEvents.date(after: generalUpdatedAt) else { return }
        generalUpdatedAt = next
        let tags = Nip51Lists.buildGeneralRelayTags(generalRelays)
        publish(kind: Nip51Lists.kindRelayList, tags: tags,
                createdAt: generalUpdatedAt, keypair: keypair)
        saveGeneral(pubkey: keypair.pubkey)
    }

    private func publishDm(keypair: Keypair) {
        guard Signer.canSign(keypair) else { return }
        guard let next = CheckedEvents.date(after: dmUpdatedAt) else { return }
        dmUpdatedAt = next
        let tags = Nip51Lists.buildRelaySetListTags(dmRelays)
        // Also send the announcement to the DM relays themselves, so peers querying any of
        // those inboxes can resolve the latest list (matches Android's sendToDmRelays).
        publish(kind: Nip51Lists.kindDmRelays, tags: tags,
                createdAt: dmUpdatedAt, keypair: keypair,
                extraRelays: dmRelays)
        saveDm(pubkey: keypair.pubkey)
    }

    private func publishSearch(keypair: Keypair) {
        guard Signer.canSign(keypair) else { return }
        guard let next = CheckedEvents.date(after: searchUpdatedAt) else { return }
        searchUpdatedAt = next
        let tags = Nip51Lists.buildRelaySetListTags(searchRelays)
        publish(kind: Nip51Lists.kindSearchRelays, tags: tags,
                createdAt: searchUpdatedAt, keypair: keypair)
        saveSearch(pubkey: keypair.pubkey)
    }

    private func publishBlocked(keypair: Keypair) {
        guard Signer.canSign(keypair) else { return }
        guard let next = CheckedEvents.date(after: blockedUpdatedAt) else { return }
        blockedUpdatedAt = next
        let tags = Nip51Lists.buildRelaySetListTags(blockedRelays)
        publish(kind: Nip51Lists.kindBlockedRelays, tags: tags,
                createdAt: blockedUpdatedAt, keypair: keypair)
        saveBlocked(pubkey: keypair.pubkey)
    }

    private func publish(kind: Int, tags: [[String]], createdAt: Int,
                         keypair: Keypair,
                         extraRelays: [String] = []) {
        let pubkey = keypair.pubkey
        let relays = Array(Set(topWriteRelays(pubkey: pubkey) + Self.indexerRelays + extraRelays))
        Task.detached { [send] in
            guard let event = try? await Signer.sign(
                keypair: keypair,
                kind: kind,
                tags: tags,
                content: "",
                createdAt: createdAt
            ) else { return }
            await send(event, relays)
            await EventStore.shared.persist([event])
            if kind == Nip51Lists.kindRelayList {
                await MainActor.run { RelayListRepository.shared.ingest(event, certain: true) }
            }
        }
    }

    // MARK: - Helpers

    private func topWriteRelays(pubkey: String) -> [String] {
        if let board = RelayScoreBoard.load(pubkey: pubkey) {
            let top = board.scoredRelays.prefix(5).map(\.url)
            if !top.isEmpty { return top }
        }
        return ["wss://relay.primal.net", "wss://nos.lol"]
    }
}
