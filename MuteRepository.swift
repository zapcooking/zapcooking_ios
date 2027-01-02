import Foundation
import Observation

/// Per-account store for muted words, blocked pubkeys, and muted thread roots, mirroring
/// Android's `MuteRepository`. Backed by per-pubkey UserDefaults entries and synced to
/// relays as a NIP-51 kind:10000 event with a NIP-44-encrypted private body.
///
/// Words are stored already-lowercased so the hot-path substring check in `SafetyFilter`
/// avoids per-event allocation.
@Observable
@MainActor
final class MuteRepository {
    static let shared = MuteRepository()

    private(set) var activePubkey: String?
    private(set) var mutedWords: Set<String> = []
    private(set) var blockedPubkeys: Set<String> = []
    private(set) var mutedThreads: Set<String> = []
    /// The date of the published list the entries here come from. 0 when it isn't known to be a
    /// checked one (`CheckedMark`): nothing is published then.
    private(set) var lastUpdatedAt: Int = 0

    /// Entries the published list may not have. They stay when a list arrives from a relay:
    /// losing a block is worse than one entry too many.
    @ObservationIgnored private var unpublished = Unpublished()
    /// It's certain that this account has no published list.
    @ObservationIgnored private var hasNoList = false
    @ObservationIgnored private var learning: Task<Void, Never>?

    private struct Unpublished: Codable, Equatable {
        var added: Nip51Mute.Lists = .empty
        var removed: Nip51Mute.Lists = .empty
        /// The user changed something that isn't published yet. Entries only carried over from
        /// an older version wait for the next change.
        var changed = false
        /// Compared with the list the account has published for certain, so what's left here
        /// really isn't in it.
        var compared = false
    }

    @ObservationIgnored private var binding = false
    @ObservationIgnored private var activePrivkey32: Data?
    @ObservationIgnored private var activeKeypair: Keypair?
    @ObservationIgnored private var syncSubscription: RelaySubscription?
    @ObservationIgnored private var syncListener: Task<Void, Never>?

    private let requests: AccountRequests
    private let list: OwnEventReader
    private let send: (_ event: NostrEvent, _ relays: [String]) async -> Void

    init(
        requests: AccountRequests? = nil, list: OwnEventReader? = nil,
        send: @escaping (NostrEvent, [String]) async -> Void = { _ = await RelayPool.publish(event: $0, to: $1, timeout: 6) }
    ) {
        self.requests = requests ?? AccountRequests()
        self.list = list ?? OwnEventReader()
        self.send = send
    }

    // MARK: - Lifecycle

    func bind(activePubkey pk: String, privkey32: Data?, keypair: Keypair? = nil) {
        binding = true
        defer { binding = false }
        unbindSync()
        activePubkey = pk
        activePrivkey32 = privkey32
        activeKeypair = keypair
        let d = UserDefaults.standard
        mutedWords = Set(d.stringArray(forKey: Self.wordsKey(pk)) ?? [])
        // Lowercase on load so historical entries written before
        // `blockUser` normalized the input (and any uppercase hex pubkeys
        // received via `merge(event:)`) still match the lowercase pubkeys
        // that come off the wire from relays.
        blockedPubkeys = Set((d.stringArray(forKey: Self.pubkeysKey(pk)) ?? []).map { $0.lowercased() })
        mutedThreads = Set(d.stringArray(forKey: Self.threadsKey(pk)) ?? [])
        lastUpdatedAt = CheckedMark.date(Nip51Mute.kindMuteList, pk, saved: d.integer(forKey: Self.updatedAtKey(pk)))
        hasNoList = false
        if let data = d.data(forKey: Self.unpublishedKey(pk)),
           let saved = try? JSONDecoder().decode(Unpublished.self, from: data) {
            unpublished = saved
        } else {
            unpublished = Unpublished()
            // Saved by a version that didn't check the list: keep all of it.
            if lastUpdatedAt == 0, !(mutedWords.isEmpty && blockedPubkeys.isEmpty && mutedThreads.isEmpty) {
                for key in [Self.wordsKey(pk), Self.pubkeysKey(pk), Self.threadsKey(pk)] { CheckedMark.keepOld(key) }
                unpublished.added = Nip51Mute.Lists(pubkeys: blockedPubkeys, words: mutedWords, threads: mutedThreads)
                saveUnpublished(pk)
            }
        }

        // Install a synchronous SafetyFilter snapshot from the local mute
        // state so any view model that opens before `MainView`'s async
        // `rebuildSnapshot()` finishes (NotificationsViewModel races MainView's
        // .task on cold launch) still sees the blocked-pubkey set. WoT data
        // arrives via the async rebuild that runs right after.
        SafetyFilter.shared.install(SafetyFilterSnapshot(
            mutedWords: mutedWords,
            blockedPubkeys: blockedPubkeys,
            mutedThreads: mutedThreads,
            wotEnabled: false,
            qualifiedNetwork: [],
            userPubkey: pk,
            reportedEventIds: ReportedContent.shared.eventIds,
            reportedPubkeys: ReportedContent.shared.pubkeys
        ))

        // One-time sweep: purge on-disk content for every author already on the
        // block list. `persist` blocks only *new* events and `removeByAuthor`
        // only *newly*-blocked authors — neither covers content stored before an
        // author was blocked (or before this source-level filter shipped).
        // Idempotent; a no-op when nothing matches.
        // Only the member's own list: what the app blocks is hidden, never deleted.
        let blockedSnapshot = blockedPubkeys
        if !blockedSnapshot.isEmpty {
            Task.detached { await EventStore.shared.removeBlockedAuthors(blockedSnapshot) }
        }
    }

    func unbind() {
        binding = true
        defer { binding = false }
        unbindSync()
        activePubkey = nil
        activePrivkey32 = nil
        activeKeypair = nil
        mutedWords = []
        blockedPubkeys = []
        mutedThreads = []
        lastUpdatedAt = 0
        unpublished = Unpublished()
        hasNoList = false
    }

    private func unbindSync() {
        learning?.cancel()
        learning = nil
        syncListener?.cancel()
        syncListener = nil
        syncSubscription?.cancel()
        syncSubscription = nil
    }

    // MARK: - Mutators

    func addMutedWord(_ word: String) {
        let normalized = word.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty, !mutedWords.contains(normalized) else { return }
        mutedWords.insert(normalized)
        commitChange(added: .init(words: [normalized]))
    }

    func removeMutedWord(_ word: String) {
        let normalized = word.lowercased()
        guard mutedWords.remove(normalized) != nil else { return }
        commitChange(removed: .init(words: [normalized]))
    }

    /// Guideline 1.2: "Blocking should also notify the developer." Every
    /// user-initiated block is handed here as a `BlockRecord`, for a signed
    /// NIP-98 POST to zap.cooking that records it for aggregation (which
    /// pubkeys get blocked repeatedly). Unset until that endpoint exists —
    /// nothing is sent, and the block confirmation promises nothing. Blocks
    /// arriving by kind-10000 sync from another device do not pass here; the
    /// device that made them already did.
    @ObservationIgnored var blockRecorder: (@MainActor (BlockRecord) -> Void)?

    func blockUser(_ pubkey: String, context: BlockContext) {
        let normalized = pubkey.lowercased()
        guard !normalized.isEmpty, !blockedPubkeys.contains(normalized) else { return }
        blockedPubkeys.insert(normalized)
        commitChange(added: .init(pubkeys: [normalized]))
        // Grouped notification rows (`user replied`, multi-actor reactions)
        // need a regroup, not just a filter.
        NotificationRepository.shared.purgeAuthor(normalized)
        // Same path as a report: snapshot installed now, every open surface
        // drops the author's content without a refresh.
        ContentHide.broadcast(pubkeys: [normalized], hiddenAuthors: [normalized])
        // Eagerly purge their cached events so feed reseeds and notification
        // hydration can't resurface them.
        Task.detached { await EventStore.shared.removeByAuthor(normalized) }
        if let blocker = activePubkey {
            blockRecorder?(BlockRecord(
                blocker: blocker,
                blocked: normalized,
                context: context,
                createdAt: NostrClock.now()
            ))
        }
    }

    func unblockUser(_ pubkey: String) {
        let normalized = pubkey.lowercased()
        guard blockedPubkeys.remove(normalized) != nil else { return }
        commitChange(removed: .init(pubkeys: [normalized]))
    }

    func muteThread(_ rootEventId: String) {
        guard !rootEventId.isEmpty, !mutedThreads.contains(rootEventId) else { return }
        mutedThreads.insert(rootEventId)
        commitChange(added: .init(threads: [rootEventId]))
    }

    func unmuteThread(_ rootEventId: String) {
        guard mutedThreads.remove(rootEventId) != nil else { return }
        commitChange(removed: .init(threads: [rootEventId]))
    }

    func containsMutedWord(_ content: String) -> Bool {
        guard !mutedWords.isEmpty else { return false }
        let lower = content.lowercased()
        for w in mutedWords where lower.contains(w) { return true }
        return false
    }

    /// Accounts blocked everywhere in the app, for every member. Kept apart from
    /// `blockedPubkeys`: that is the member's own list, saved, published as their
    /// kind-10000 mute list and shown in Safety settings, and these must never be.
    nonisolated static let appBlockedPubkeys: Set<String> = [
        // Three spam accounts, blocked 2026-12-21
        "3c0102537468870c595b65aac0e15869d18e268c055ad044c0aa40db5222b903",
        "22cdf49c0c0b39ab4d7eafb500e1ca69efa7a0c91edf418d9a848b6f18997a67",
        "e859f7912433cf3d3551e07dc31f9c964d4b464e3ff1449ddf0c2fbf8abc8d7f",
    ]

    /// Keys are hex, so letter case doesn't matter.
    nonisolated static func isAppBlocked(_ pubkey: String) -> Bool { appBlockedPubkeys.contains(pubkey.lowercased()) }

    /// Whether `event` is by one of these accounts, or is a live stream that names one as its
    /// host. A streaming service signs the stream, so its author says nothing.
    nonisolated static func isAppBlocked(event: NostrEvent) -> Bool {
        isAppBlocked(event.pubkey) || (event.kind == 30311 && event.tags.contains {
            $0.count >= 4 && $0[0] == "p" && $0[3].caseInsensitiveCompare("Host") == .orderedSame && isAppBlocked($0[1])
        })
    }

    /// Blocked by the member, or for everyone by the app. Mute buttons read
    /// `blockedPubkeys` instead: an app block isn't the member's to undo.
    func isBlocked(_ pubkey: String) -> Bool { blockedPubkeys.contains(pubkey) || Self.isAppBlocked(pubkey) }

    func isThreadMuted(_ rootEventId: String) -> Bool { mutedThreads.contains(rootEventId) }

    // MARK: - Sync

    /// Build a fresh kind:10000 event reflecting the current state and publish to the user's
    /// write relays. Self-encrypted via NIP-44; tags are empty so other clients see only an
    /// opaque blob. Only builds on a checked list, or on being sure that there is none; until
    /// then the change works on this phone and waits.
    func republish() async {
        guard lastUpdatedAt > 0 || hasNoList else {
            learnList()
            return
        }
        guard let pk = activePubkey, let signKeypair else { return }
        let words = mutedWords
        let pubkeys = blockedPubkeys
        let threads = mutedThreads
        let publishing = unpublished
        let base = lastUpdatedAt
        guard let createdAt = CheckedEvents.date(after: base) else { return }
        do {
            let event = try await Nip51Mute.buildSignedMuteEvent(
                keypair: signKeypair,
                blockedPubkeys: pubkeys,
                mutedWords: words,
                mutedThreads: threads,
                createdAt: createdAt
            )
            guard activePubkey == pk else { return }
            // The list changed while signing: build on the new one.
            guard lastUpdatedAt == base else {
                if unpublished.changed { await republish() }
                return
            }
            lastUpdatedAt = createdAt
            saveDate(pk)
            if unpublished == publishing {
                unpublished = Unpublished()
                saveUnpublished(pk)
            }
            let writeRelays = await RelayListRepository.shared.getWriteRelays(pk)
            let relays = writeRelays.isEmpty ? Self.fallbackRelays : writeRelays
            await send(event, relays)
        } catch {
            // Encryption / signing failure: keep the local state so the user isn't left without
            // their list. Next mutation will re-attempt.
        }
    }

    /// Open a long-lived subscription for our own kind:10000 and merge any newer event we see.
    /// Also kicks one immediate `RelayPool.query` for fast hydration on launch.
    func startSync(keypair: Keypair) {
        guard let pk = activePubkey, keypair.pubkey == pk else { return }
        unbindSync()
        let pubkey = pk
        let requests = requests

        // All of this is this account's, also when part of it runs after a switch.
        RelayRequest.$account.withValue(pubkey) {
            Task { [weak self] in
                // Union write relays + fallback relays so the mute list still
                // resolves when the user's NIP-65 write set is exotic (paid /
                // filter / private relays that don't carry the kind-10000) and
                // their actual mute event lives on a public big-relay set
                // (damus / primal / nos.lol). Without this union, a user whose
                // 12 write relays don't include any of those big-relay hosts
                // would never sync their existing mute list.
                let writeRelays = await requests.writeRelays(pubkey)
                var seen = Set<String>()
                var relays: [String] = []
                for r in writeRelays where seen.insert(r).inserted { relays.append(r) }
                for r in Self.fallbackRelays where seen.insert(r).inserted { relays.append(r) }
                let filter = NostrFilter(kinds: [Nip51Mute.kindMuteList], authors: [pubkey], limit: 5)
                // Quick hydration first.
                let initial = await requests.query(relays, filter, 6)
                if let newest = CheckedEvents.newest(initial, kind: Nip51Mute.kindMuteList, by: pubkey) {
                    await self?.merge(event: newest, keypair: keypair, certain: false)
                }
                // Another account can be active by now, with a request under the same id.
                guard let self, self.activePubkey == pubkey, requests.isActive(pubkey) else { return }
                if self.needsPublishedList {
                    // This also publishes what is still waiting.
                    self.learnList(atStart: true)
                } else if self.unpublished.changed {
                    await self.republish()
                }
                guard self.activePubkey == pubkey, requests.isActive(pubkey) else { return }
                let sub = requests.subscribe(relays, filter, "mute-self-sync", true)
                self.syncSubscription = sub
                self.syncListener = Task { [weak self] in
                    for await (event, _) in sub.events {
                        await self?.merge(event: event, keypair: keypair, certain: false)
                    }
                }
            }
        }
    }

    /// The bound keypair, so remote-signer accounts can publish too, or one made from the
    /// cached privkey32 for older callers that don't hand us the keypair at bind time.
    private var signKeypair: Keypair? {
        if let activeKeypair, activeKeypair.pubkey == activePubkey { return activeKeypair }
        guard let activePubkey, let activePrivkey32 else { return nil }
        return Keypair(privkey: Hex.encode(activePrivkey32), pubkey: activePubkey)
    }

    /// The list here was saved without a check, or entries wait that weren't compared with the
    /// published one.
    private var needsPublishedList: Bool {
        guard let pk = activePubkey else { return false }
        if lastUpdatedAt == 0, UserDefaults.standard.integer(forKey: Self.updatedAtKey(pk)) > 0 { return true }
        return !unpublished.compared && (unpublished.changed || unpublished.added != .empty || unpublished.removed != .empty)
    }

    /// Reads the published list, then publishes what waits for it. If that fails, it's tried again
    /// with the next change and at the next start.
    private func learnList(atStart: Bool = false) {
        guard learning == nil, let pk = activePubkey, let keypair = signKeypair, Signer.canSign(keypair) else { return }
        let kind = Nip51Mute.kindMuteList
        let saved = atStart && lastUpdatedAt == 0 ? [kind: UserDefaults.standard.integer(forKey: Self.updatedAtKey(pk))] : [:]
        learning = RelayRequest.$account.withValue(pk) {
            Task { [weak self, list] in
                let answer = await list.read([kind], pk, saved: saved)[kind] ?? .failed
                guard let self, !Task.isCancelled, self.activePubkey == pk else { return }
                self.learning = nil
                switch answer {
                case .found(let event): await self.merge(event: event, keypair: keypair, certain: true)
                case .none: self.hasNoList = true
                case .failed:
                    // A waiting change decides like any other edit, or it could wait for ever.
                    if !saved.isEmpty, self.unpublished.changed { return self.learnList() }
                }
                guard self.activePubkey == pk, self.unpublished.changed,
                      self.lastUpdatedAt > 0 || self.hasNoList else { return }
                await self.republish()
            }
        }
    }

    /// Apply an inbound kind:10000 if the account signed it and it's newer than our local state. Merges decrypted
    /// private body with any public tags (some clients still publish public ["p", x]).
    ///
    /// `certain` when it comes from `OwnEventReader`. Only that list may replace an unchecked one
    /// with an older one, and only that one tells which waiting entries are published already: a
    /// quick read can bring an old list. It's also compared when this phone has it by now.
    func merge(event: NostrEvent, keypair: Keypair, certain: Bool) async {
        func isWanted() -> Bool {
            certain ? event.createdAt >= max(lastUpdatedAt, 1) : event.createdAt > lastUpdatedAt
        }
        guard event.kind == Nip51Mute.kindMuteList,
              event.pubkey == activePubkey, isWanted(),
              certain || CheckedMark.quickReadMayUse(
                  event, saved: UserDefaults.standard.integer(forKey: Self.updatedAtKey(event.pubkey))
              ),
              event.hasValidSignature() else { return }
        // The decrypt below can await a remote signer for seconds; `bind` may
        // swap accounts underneath it. Re-check after the await so an
        // old-account list never lands in the new account's state.
        let requestPubkey = activePubkey

        var parsed: Nip51Mute.Lists
        var isWhole = true
        do {
            parsed = try await Nip51Mute.decryptAndParse(event: event, keypair: keypair)
        } catch {
            // A remote signer that didn't answer is a transient failure:
            // adopting the public tags alone would drop the private entries,
            // and the next mute would republish the list without them. Keep
            // local state; a later sync event retries.
            if keypair.isRemote { return }
            parsed = Nip51Mute.parsePublicTags(event: event)
            isWhole = false
        }
        parsed.pubkeys = Set(parsed.pubkeys.map { $0.lowercased() })
        // Re-check after the (possibly slow, remote) decrypt: a newer event,
        // a local edit, or an account switch may have landed meanwhile.
        guard let pk = requestPubkey, pk == activePubkey, isWanted() else { return }

        if certain, isWhole {
            // Kept any longer, they would undo what the user changes on another device later.
            unpublished.added = unpublished.added.subtracting(parsed)
            unpublished.removed = unpublished.removed.subtracting(unpublished.removed.subtracting(parsed))
            if unpublished.added == .empty, unpublished.removed == .empty { unpublished.changed = false }
            unpublished.compared = true
            saveUnpublished(pk)
        }
        await apply(parsed.union(unpublished.added).subtracting(unpublished.removed), updatedAt: event.createdAt)
    }

    /// Adopt a mute list that Lazarus data recovery just republished, so the
    /// next mute or block here builds on the restored list instead of the
    /// clobbered one. The private items arrive already decrypted (NIP-44, or
    /// legacy NIP-04 content that `merge` can't read), and an equal
    /// `created_at` still applies: the live sync subscription may have merged
    /// the same event first and, for NIP-04 content, kept only its public tags.
    func adoptRecovered(event: NostrEvent, privateTags: [[String]]?) async {
        guard event.kind == Nip51Mute.kindMuteList,
              event.pubkey == activePubkey,
              event.createdAt >= lastUpdatedAt else { return }
        var parsed = Nip51Mute.parsePublicTags(event: event)
        if let privateTags,
           let data = try? JSONSerialization.data(withJSONObject: privateTags),
           let json = String(data: data, encoding: .utf8) {
            let priv = Nip51Mute.parsePrivateBody(json)
            parsed.pubkeys.formUnion(priv.pubkeys)
            parsed.words.formUnion(priv.words)
            parsed.threads.formUnion(priv.threads)
        }
        // The user chose this version.
        unpublished = Unpublished()
        saveUnpublished(event.pubkey)
        await apply(parsed, updatedAt: event.createdAt)
    }

    /// Replace local mute state with `parsed`, purge newly blocked authors
    /// from open views, persist, and rebuild the safety snapshot.
    private func apply(_ parsed: Nip51Mute.Lists, updatedAt: Int) async {
        let previousBlocked = blockedPubkeys
        mutedWords = parsed.words
        // Lowercase here too — NIP-51 mute entries from other clients can be
        // mixed-case hex; they'd otherwise miss the lowercase pubkey from a
        // relay event in `SafetyFilter.shouldDrop`.
        blockedPubkeys = Set(parsed.pubkeys.map { $0.lowercased() })
        mutedThreads = parsed.threads
        lastUpdatedAt = updatedAt

        // Newly-arrived block entries that we didn't have before need their
        // in-memory traces purged from open view state — without this, a fresh
        // mute list arriving from relay sync after the first paint leaves
        // already-rendered cards / notification rows from those authors
        // visible until the next cold launch.
        let newlyBlocked = blockedPubkeys.subtracting(previousBlocked)
        if !newlyBlocked.isEmpty {
            for pk in newlyBlocked {
                NotificationRepository.shared.purgeAuthor(pk)
                Task.detached { await EventStore.shared.removeByAuthor(pk) }
            }
            // Same path as a local block (snapshot installed synchronously,
            // then every open surface drops their content).
            ContentHide.broadcast(pubkeys: newlyBlocked, hiddenAuthors: newlyBlocked)
        }

        guard let pk = activePubkey else { return }
        let d = UserDefaults.standard
        d.set(Array(mutedWords), forKey: Self.wordsKey(pk))
        d.set(Array(blockedPubkeys), forKey: Self.pubkeysKey(pk))
        d.set(Array(mutedThreads), forKey: Self.threadsKey(pk))
        saveDate(pk)
        await SafetyFilter.shared.rebuildSnapshot()
    }

    // MARK: - Storage keys

    static func wordsKey(_ pubkey: String) -> String { "muted_words_\(pubkey)" }
    static func pubkeysKey(_ pubkey: String) -> String { "blocked_pubkeys_\(pubkey)" }
    static func threadsKey(_ pubkey: String) -> String { "muted_threads_\(pubkey)" }
    static func updatedAtKey(_ pubkey: String) -> String { "mute_list_updated_at_\(pubkey)" }

    nonisolated static func unpublishedKey(_ pubkey: String) -> String { "mute_list_unpublished_\(pubkey)" }

    private func saveDate(_ pubkey: String) {
        UserDefaults.standard.set(lastUpdatedAt, forKey: Self.updatedAtKey(pubkey))
        CheckedMark.set(Nip51Mute.kindMuteList, pubkey, date: lastUpdatedAt)
    }

    private func saveUnpublished(_ pubkey: String) {
        UserDefaults.standard.set(try? JSONEncoder().encode(unpublished), forKey: Self.unpublishedKey(pubkey))
    }

    static let fallbackRelays = RelayDefaults.fallbacks

    // MARK: - Private

    private func commitChange(added: Nip51Mute.Lists = .empty, removed: Nip51Mute.Lists = .empty) {
        if binding { return }
        guard let pk = activePubkey else { return }
        unpublished.added = unpublished.added.subtracting(removed).union(added)
        unpublished.removed = unpublished.removed.subtracting(added).union(removed)
        unpublished.changed = true
        saveUnpublished(pk)
        let d = UserDefaults.standard
        d.set(Array(mutedWords), forKey: Self.wordsKey(pk))
        d.set(Array(blockedPubkeys), forKey: Self.pubkeysKey(pk))
        d.set(Array(mutedThreads), forKey: Self.threadsKey(pk))
        Task { await SafetyFilter.shared.rebuildSnapshot() }
        Task { [weak self] in await self?.republish() }
    }
}

/// Where a block was made. Carried to `MuteRepository.blockRecorder` as the
/// record's context — a block is not an allegation, so this says where the
/// user was, not what was wrong.
nonisolated enum BlockContext: Equatable, Sendable {
    /// From a post, recipe or article card / detail.
    case event(id: String, kind: Int)
    /// From the person's profile.
    case profile
    /// From a NIP-29 room (message menu or member list).
    case groupRoom(groupId: String, relayUrl: String)
}

/// One user-initiated block, as handed to `MuteRepository.blockRecorder`.
/// Pubkeys are lowercase hex.
nonisolated struct BlockRecord: Equatable, Sendable {
    let blocker: String
    let blocked: String
    let context: BlockContext
    let createdAt: Int
}

extension Notification.Name {
    /// Posted (via `ContentHide.broadcast`) for each newly-hidden author — a
    /// block, a relay-synced block, or a profile report. `object` is the
    /// lowercased pubkey. The thread swaps their rows for the blocked
    /// placeholder; notifications re-filter.
    static let userBlocked = Notification.Name("WispUserBlocked")
}
