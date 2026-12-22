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
    private(set) var lastUpdatedAt: Int = 0

    @ObservationIgnored private var binding = false
    @ObservationIgnored private var activePrivkey32: Data?
    @ObservationIgnored private var activeKeypair: Keypair?
    @ObservationIgnored private var syncSubscription: RelaySubscription?
    @ObservationIgnored private var syncListener: Task<Void, Never>?

    private let requests: AccountRequests

    init(requests: AccountRequests? = nil) {
        self.requests = requests ?? AccountRequests()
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
        lastUpdatedAt = d.integer(forKey: Self.updatedAtKey(pk))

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
    }

    private func unbindSync() {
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
        commitChange()
    }

    func removeMutedWord(_ word: String) {
        let normalized = word.lowercased()
        guard mutedWords.remove(normalized) != nil else { return }
        commitChange()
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
        commitChange()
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
        commitChange()
    }

    func muteThread(_ rootEventId: String) {
        guard !rootEventId.isEmpty, !mutedThreads.contains(rootEventId) else { return }
        mutedThreads.insert(rootEventId)
        commitChange()
    }

    func unmuteThread(_ rootEventId: String) {
        guard mutedThreads.remove(rootEventId) != nil else { return }
        commitChange()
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
    /// opaque blob.
    func republish() async {
        // Prefer the bound keypair so remote-signer accounts can publish too;
        // synthesize a local keypair from the cached privkey32 for older
        // callers that don't yet hand us the keypair at bind time.
        guard let pk = activePubkey else { return }
        let signKeypair: Keypair
        if let kp = activeKeypair, kp.pubkey == pk {
            signKeypair = kp
        } else if let priv = activePrivkey32 {
            signKeypair = Keypair(privkey: Hex.encode(priv), pubkey: pk)
        } else {
            return
        }
        let words = mutedWords
        let pubkeys = blockedPubkeys
        let threads = mutedThreads
        let createdAt = max(NostrClock.now(), lastUpdatedAt + 1)
        do {
            let event = try await Nip51Mute.buildSignedMuteEvent(
                keypair: signKeypair,
                blockedPubkeys: pubkeys,
                mutedWords: words,
                mutedThreads: threads,
                createdAt: createdAt
            )
            lastUpdatedAt = createdAt
            UserDefaults.standard.set(createdAt, forKey: Self.updatedAtKey(pk))
            let writeRelays = await RelayListRepository.shared.getWriteRelays(pk)
            let relays = writeRelays.isEmpty ? Self.fallbackRelays : writeRelays
            _ = await RelayPool.publish(event: event, to: relays, timeout: 6)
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
                for event in initial {
                    await self?.merge(event: event, keypair: keypair)
                }
                // Another account can be active by now, with a request under the same id.
                guard let self, self.activePubkey == pubkey, requests.isActive(pubkey) else { return }
                let sub = requests.subscribe(relays, filter, "mute-self-sync", true)
                self.syncSubscription = sub
                self.syncListener = Task { [weak self] in
                    for await (event, _) in sub.events {
                        await self?.merge(event: event, keypair: keypair)
                    }
                }
            }
        }
    }

    /// Apply an inbound kind:10000 if it's newer than our local state. Merges decrypted
    /// private body with any public tags (some clients still publish public ["p", x]).
    func merge(event: NostrEvent, keypair: Keypair) async {
        guard event.kind == Nip51Mute.kindMuteList,
              event.pubkey == activePubkey,
              event.createdAt > lastUpdatedAt else { return }
        // The decrypt below can await a remote signer for seconds; `bind` may
        // swap accounts underneath it. Re-check after the await so an
        // old-account list never lands in the new account's state.
        let requestPubkey = activePubkey

        let parsed: Nip51Mute.Lists
        do {
            parsed = try await Nip51Mute.decryptAndParse(event: event, keypair: keypair)
        } catch {
            // A remote signer that didn't answer is a transient failure:
            // adopting the public tags alone would drop the private entries,
            // and the next mute would republish the list without them. Keep
            // local state; a later sync event retries.
            if keypair.isRemote { return }
            parsed = Nip51Mute.parsePublicTags(event: event)
        }
        // Re-check after the (possibly slow, remote) decrypt: a newer event,
        // a local edit, or an account switch may have landed meanwhile.
        guard event.pubkey == requestPubkey, requestPubkey == activePubkey,
              event.createdAt > lastUpdatedAt else { return }

        await apply(parsed, updatedAt: event.createdAt)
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
        d.set(lastUpdatedAt, forKey: Self.updatedAtKey(pk))
        await SafetyFilter.shared.rebuildSnapshot()
    }

    // MARK: - Storage keys

    static func wordsKey(_ pubkey: String) -> String { "muted_words_\(pubkey)" }
    static func pubkeysKey(_ pubkey: String) -> String { "blocked_pubkeys_\(pubkey)" }
    static func threadsKey(_ pubkey: String) -> String { "muted_threads_\(pubkey)" }
    static func updatedAtKey(_ pubkey: String) -> String { "mute_list_updated_at_\(pubkey)" }

    static let fallbackRelays = RelayDefaults.fallbacks

    // MARK: - Private

    private func commitChange() {
        if binding { return }
        guard let pk = activePubkey else { return }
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
