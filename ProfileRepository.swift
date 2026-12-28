import Foundation

@MainActor
final class ProfileRepository {
    static let shared = ProfileRepository()

    private var cache: [String: ProfileData] = [:]
    private var timestamps: [String: Int] = [:]

    /// Per-pubkey inflight ensure task. Stops a wave of row renders from kicking
    /// off N parallel indexer queries for the same pubkey — every caller awaits
    /// the same task. Mirrors Jumble's `DataLoader` and Primal's per-subid
    /// coalescing.
    private var inflight: [String: Task<ProfileData?, Never>] = [:]

    private static let indexerRelays = RelayDefaults.indexers

    func get(_ pubkey: String) -> ProfileData? {
        // A name and picture saved before the app blocked this account.
        if MuteRepository.isAppBlocked(pubkey) { return nil }
        if let cached = cache[pubkey] { return cached }
        return loadFromDefaults(pubkey)
    }

    func getAll(_ pubkeys: [String]) -> [String: ProfileData] {
        var result: [String: ProfileData] = [:]
        for pk in pubkeys {
            if let p = get(pk) { result[pk] = p }
        }
        return result
    }

    /// Ensure every requested pubkey is in the cache, kicking a single batched
    /// indexer query for any that aren't. Returns the merged dict (cached +
    /// freshly fetched). Pubkeys whose kind-0 didn't resolve are absent from
    /// the result. Safe to call repeatedly — concurrent callers asking for the
    /// same missing pubkey share a single inflight fetch.
    @discardableResult
    func ensure(_ pubkeys: [String]) async -> [String: ProfileData] {
        var result: [String: ProfileData] = [:]
        var missing: [String] = []
        var awaiting: [String] = []
        for pk in pubkeys {
            if let cached = get(pk) {
                result[pk] = cached
            } else if inflight[pk] != nil {
                awaiting.append(pk)
            } else {
                missing.append(pk)
            }
        }

        if !missing.isEmpty {
            let fetchTask = Task { [weak self] () -> [String: ProfileData] in
                guard let self else { return [:] }
                return await self.runFetch(pubkeys: missing)
            }
            // Register a per-pubkey continuation task so concurrent callers asking
            // for the same key just await the shared fetch.
            for pk in missing {
                inflight[pk] = Task { [weak self] in
                    let dict = await fetchTask.value
                    self?.inflight[pk] = nil
                    return dict[pk]
                }
            }
            let dict = await fetchTask.value
            for pk in missing {
                if let p = dict[pk] { result[pk] = p }
            }
        }

        for pk in awaiting {
            if let task = inflight[pk], let p = await task.value {
                result[pk] = p
            }
        }

        return result
    }

    private func runFetch(pubkeys: [String]) async -> [String: ProfileData] {
        var out: [String: ProfileData] = [:]
        for batch in pubkeys.chunked(into: 150) {
            // `waitForAllRelays: true` is critical here. The default fast-path in
            // `RelayPool.query` cancels every relay 1.5s after the *first* EOSE,
            // which silently drops profiles that only live on slower relays — a
            // single fast empty relay (e.g. damus.io with no kind-0 for the chunk)
            // would cancel nostrarchives.com mid-stream and we'd return partial
            // results. Profile batches are the exact "rare event might live on
            // any single relay" case the comment in `query` calls out.
            let events = await RelayPool.query(
                relays: Self.indexerRelays,
                filter: NostrFilter(kinds: [0], authors: batch),
                timeout: 8,
                waitForAllRelays: true
            )
            for (pubkey, event) in CheckedEvents.newestByAuthor(events, kind: 0) {
                if let profile = updateFromEvent(event) { out[pubkey] = profile }
            }
        }
        return out
    }

    /// Saves a profile with a valid signature, unless this phone has it already or a newer one.
    /// Returns the profile in use now.
    @discardableResult
    func updateFromEvent(_ event: NostrEvent) -> ProfileData? {
        guard event.kind == 0 else { return nil }
        let current = get(event.pubkey)
        if let existing = timestamps[event.pubkey], event.createdAt <= existing { return current }
        guard event.hasValidSignature() else { return current }
        return save(event) ?? current
    }

    #if DEBUG
    /// For the screenshot harnesses, whose made-up people have no keys.
    func showUnsigned(_ event: NostrEvent) { save(event) }
    #endif

    @discardableResult
    private func save(_ event: NostrEvent) -> ProfileData? {
        guard let data = event.content.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let emojiMap = ContentParser.parseEmojiTags(event.tags)
        let profile = ProfileData(pubkey: event.pubkey, json: json, emojiMap: emojiMap)
        cache[event.pubkey] = profile
        timestamps[event.pubkey] = event.createdAt
        saveToDefaults(event.pubkey, profile, event.createdAt)
        // Aggressively pull the avatar bytes so any subsequent CachedAvatarView
        // renders from cache without a network round-trip. Also pre-load any
        // custom-emoji images declared by this profile so `EmojiText` doesn't
        // flash shortcodes when the name first appears.
        if let pic = profile.picture {
            Task { await AvatarPrefetcher.shared.enqueue(pic) }
        }
        for url in emojiMap.values {
            EmojiImageCache.shared.ensureLoaded(url)
        }
        return profile
    }

    // MARK: - Private

    private static let emojiKeySuffix = "_emoji"

    private func saveToDefaults(_ pubkey: String, _ profile: ProfileData, _ timestamp: Int) {
        let dict: [String: String] = [
            "name": profile.name,
            "display_name": profile.displayName,
            "picture": profile.picture,
            "banner": profile.banner,
            "about": profile.about,
            "nip05": profile.nip05,
            "lud16": profile.lud16
        ].compactMapValues { $0 }
        // One copy of what an older version saved for our own accounts, in case it's needed.
        if CheckedMark.date(0, pubkey, saved: UserDefaults.standard.integer(forKey: "profile_ts_\(pubkey)")) == 0,
           NostrKey.accounts().contains(pubkey) { CheckedMark.keepOld("profile_\(pubkey)") }
        UserDefaults.standard.set(dict, forKey: "profile_\(pubkey)")
        CheckedMark.set(0, pubkey, date: timestamp)
        UserDefaults.standard.set(timestamp, forKey: "profile_ts_\(pubkey)")
        if !profile.emojiMap.isEmpty,
           let data = try? JSONSerialization.data(withJSONObject: profile.emojiMap) {
            UserDefaults.standard.set(data, forKey: "profile_\(pubkey)\(Self.emojiKeySuffix)")
        } else {
            UserDefaults.standard.removeObject(forKey: "profile_\(pubkey)\(Self.emojiKeySuffix)")
        }
    }

    /// Reads the persisted profile for `pubkey` directly from UserDefaults,
    /// bypassing the in-memory cache. Use this when you need the stored profile
    /// for an account that isn't the active session (e.g. account switcher rows). One saved
    /// without a check comes without its Lightning address.
    func persistedProfile(for pubkey: String) -> ProfileData? {
        savedProfile(pubkey, withAddress: isChecked(pubkey))
    }

    private func isChecked(_ pubkey: String) -> Bool { savedDate(pubkey) > 0 }

    private func savedDate(_ pubkey: String) -> Int {
        CheckedMark.date(0, pubkey, saved: UserDefaults.standard.integer(forKey: "profile_ts_\(pubkey)"))
    }

    /// `created_at` of the kind-0 behind the cached profile, 0 when unknown or not checked.
    /// Lazarus re-reads it before restoring a profile.
    func storedCreatedAt(_ pubkey: String) -> Int {
        if let ts = timestamps[pubkey] { return ts }
        return savedDate(pubkey)
    }

    /// Nil for a profile that was saved without a check, so it's fetched again.
    private func loadFromDefaults(_ pubkey: String) -> ProfileData? {
        guard isChecked(pubkey), let profile = savedProfile(pubkey, withAddress: true) else { return nil }
        cache[pubkey] = profile
        timestamps[pubkey] = savedDate(pubkey)
        return profile
    }

    private func savedProfile(_ pubkey: String, withAddress: Bool) -> ProfileData? {
        guard var dict = UserDefaults.standard.dictionary(forKey: "profile_\(pubkey)") as? [String: Any],
              !dict.isEmpty else { return nil }
        if !withAddress { dict["lud16"] = nil }
        var emojiMap: [String: String] = [:]
        if let data = UserDefaults.standard.data(forKey: "profile_\(pubkey)\(Self.emojiKeySuffix)"),
           let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: String] {
            emojiMap = parsed
        }
        return ProfileData(pubkey: pubkey, json: dict, emojiMap: emojiMap)
    }
}
