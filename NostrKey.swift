import Foundation
import Security

struct Keypair: Equatable {
    let privkey: String
    let pubkey: String
}

enum NostrKey {

    /// In-memory mirror of the "active" Keychain entry. Hot-path callers like
    /// `PostCardView`'s `myPubkey` and `EngagementRepository`'s author check
    /// previously hit `SecItemCopyMatching` on every render; one keychain
    /// round-trip is ~10–50 ms cold. Invalidated on `save`, `switchAccount`,
    /// `delete`, and `saveToKeychain(account: "active")`.
    private nonisolated(unsafe) static var _cachedActive: Keypair?
    private static let cacheLock = NSLock()

    private static func cachedActive() -> Keypair? {
        cacheLock.lock()
        let v = _cachedActive
        cacheLock.unlock()
        return v
    }

    private static func setCachedActive(_ keypair: Keypair?) {
        cacheLock.lock()
        _cachedActive = keypair
        cacheLock.unlock()
    }

    static func parseNsec(_ input: String) -> Keypair? {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)

        if trimmed.lowercased().hasPrefix("nsec1") {
            guard let (hrp, data) = Bech32.decode(trimmed),
                  hrp == "nsec", data.count == 32 else { return nil }
            guard let pub = Secp256k1.publicKey(from: data) else { return nil }
            return Keypair(privkey: Hex.encode(data), pubkey: Hex.encode(pub))
        }

        // Hex private key. Strip an optional `0x` prefix and any internal
        // whitespace so a key copied from a wallet or terminal (where the
        // value is sometimes shown with a `0x` prefix or with spaces around
        // it) still parses. The Bech32 path above already handles the
        // `nsec1` case so there's no risk of misinterpreting it here.
        var hex = trimmed
        if hex.hasPrefix("0x") || hex.hasPrefix("0X") {
            hex = String(hex.dropFirst(2))
        }
        hex.removeAll(where: { $0.isWhitespace })
        if hex.count == 64, let data = Hex.decode(hex), data.count == 32 {
            guard let pub = Secp256k1.publicKey(from: data) else { return nil }
            return Keypair(privkey: Hex.encode(data), pubkey: Hex.encode(pub))
        }

        return nil
    }

    // MARK: - Keychain

    private static let service = "com.wisp.nostr"

    /// `acceptance` is required so no path can store a key without the
    /// user's agreement to the terms. It is recorded before the key is
    /// written: a failure between the two leaves a harmless record with no
    /// key, never a key with no record.
    static func save(_ keypair: Keypair, acceptance: TermsAcceptance) {
        makeActive(keypair, acceptance: acceptance, storingKey: true)
    }

    /// `storingKey` is false for a key that's already stored: writing it again deletes it first.
    private static func makeActive(_ keypair: Keypair, acceptance: TermsAcceptance, storingKey: Bool) {
        acceptance.record(for: keypair.pubkey)
        saveToKeychain(keypair, account: "active")
        if storingKey { saveToKeychain(keypair, account: "account_\(keypair.pubkey)") }
        addToAccountList(keypair.pubkey)
        setCachedActive(keypair)
        // Adding the private key turns a watch-only account into a full one.
        if !keypair.privkey.isEmpty {
            UserDefaults.standard.removeObject(forKey: "watch_only_\(keypair.pubkey)")
        }
    }

    /// Save a watch-only account (npub/nprofile scan). Uses an empty privkey sentinel
    /// distinguishable via `isWatchOnly(pubkey:)`.
    ///
    /// An account already here with its private key or a remote signer is kept and made
    /// active instead. Use the returned keypair, which is the one now active.
    ///
    /// Throws `KeyUnreadable`, and changes nothing, if a key is stored but can't be read.
    @discardableResult
    static func saveWatchOnly(pubkey: String, acceptance: TermsAcceptance) throws -> Keypair {
        if let stored = try storedWithPrivkey(pubkey: pubkey) {
            makeActive(stored, acceptance: acceptance, storingKey: false)
            return stored
        }
        let kp = Keypair(privkey: "", pubkey: pubkey)
        save(kp, acceptance: acceptance)
        if !Nip46SessionStore.isRemoteAccount(pubkey: pubkey) {
            UserDefaults.standard.set(true, forKey: "watch_only_\(pubkey)")
        }
        return kp
    }

    /// Save a remote-signer (NIP-46) account. Same empty-privkey sentinel as
    /// watch-only; `Keypair.isRemote` tells them apart by the signer session
    /// in `Nip46SessionStore`, which the caller saves (`AccountSignIn.remote`).
    /// Clears any watch-only flag left from browsing this npub earlier.
    ///
    /// An account already here with its private key is kept and made active instead. Use the
    /// returned keypair.
    ///
    /// Throws `KeyUnreadable`, and changes nothing, if a key is stored but can't be read.
    @discardableResult
    static func saveRemote(pubkey: String, acceptance: TermsAcceptance) throws -> Keypair {
        let stored = try storedWithPrivkey(pubkey: pubkey)
        let kp = stored ?? Keypair(privkey: "", pubkey: pubkey)
        makeActive(kp, acceptance: acceptance, storingKey: stored == nil)
        UserDefaults.standard.removeObject(forKey: "watch_only_\(pubkey)")
        return kp
    }

    /// The account's stored keypair if it has a private key, or nil if there's none to lose.
    static func storedWithPrivkey(pubkey: String) throws -> Keypair? {
        let (status, data) = readKeychain(account: "account_\(pubkey)")
        guard let stored = try keypair(status: status, data: data), !stored.privkey.isEmpty else { return nil }
        return stored
    }

    /// A key is stored, but the keychain wouldn't give it out (the phone is locked, say).
    struct KeyUnreadable: LocalizedError, Equatable {
        var errorDescription: String? {
            "We couldn\u{2019}t check the keys on this phone, so nothing was changed. Unlock your phone and try again."
        }
    }

    /// What a keychain read found: nil only when the keychain says there's no such item.
    static func keypair(status: OSStatus, data: Data?) throws -> Keypair? {
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let keypair = data.flatMap({ parse($0) }) else { throw KeyUnreadable() }
        return keypair
    }

    static func isWatchOnly(pubkey: String) -> Bool {
        UserDefaults.standard.bool(forKey: "watch_only_\(pubkey)")
    }

    static func load() -> Keypair? {
        if let cached = cachedActive() { return cached }
        guard let kp = loadFromKeychain(account: "active") else { return nil }
        setCachedActive(kp)
        return kp
    }

    static func loadAccount(pubkey: String) -> Keypair? {
        loadFromKeychain(account: "account_\(pubkey)")
    }

    static func switchAccount(pubkey: String) -> Keypair? {
        guard let keypair = loadAccount(pubkey: pubkey) else { return nil }
        saveToKeychain(keypair, account: "active")
        setCachedActive(keypair)
        return keypair
    }

    static func accounts() -> [String] {
        UserDefaults.standard.stringArray(forKey: "wisp_accounts") ?? []
    }

    static func delete() {
        deleteFromKeychain(account: "active")
        setCachedActive(nil)
    }

    static func deleteAccount(pubkey: String) {
        deleteFromKeychain(account: "account_\(pubkey)")
        // The signer session's app key is per-account; spec says delete it on
        // logout. (`Nip46Manager.endSession` also tells the signer, when the
        // caller can await it.)
        Nip46SessionStore.delete(pubkey: pubkey)
        MealPlanUnsent.forget(pubkey)
        if cachedActive()?.pubkey == pubkey {
            setCachedActive(nil)
        }
        var list = accounts()
        list.removeAll { $0 == pubkey }
        UserDefaults.standard.set(list, forKey: "wisp_accounts")
        let keys = [
            "onboarding_done_\(pubkey)",
            "terms_accepted_\(pubkey)",
            "watch_only_\(pubkey)",
            "follow_pubkeys_\(pubkey)",
            "follow_pubkeys_ts_\(pubkey)",
            "relay_scoreboard_v1_\(pubkey)",
            "relay_list_repair_done_\(pubkey)",
            MealPlanDeviceCopy.key(pubkey),
            GroceryDeviceCopy.recordsKey(pubkey),
            GroceryDeviceCopy.deletionsKey(pubkey),
            "latest_feed_ts_\(pubkey)",  // no longer written (#188); older installs still hold it
            FollowsSyncCursor.key(pubkey),
            // Fresh: the device-local "new since your last visit" mark
            FreshLastVisit.key(pubkey: pubkey),
            // Fresh special cards: what this account has been shown
            // (spotlight posts, recipe-box recipes, spotlight topics)
            FreshSpecialsStore.shownKey(pubkey),
            FreshSpecialsStore.recipeBoxSeenKey(pubkey),
            FreshSpecialsStore.topicHistoryKey(pubkey),
            // Feed choice and the Fresh-default marker: a removed and
            // re-added account starts as a new sign-in (FeedDefaultMigration).
            FeedKindStore.typeKey(pubkey),
            FeedKindStore.relayUrlKey(pubkey),
            FeedKindStore.relaySetKey(pubkey),
            FeedDefaultMigration.markerKey(pubkey),
            // Safety: mute lists, blocked users, muted threads, mute event timestamp
            "muted_words_\(pubkey)",
            "blocked_pubkeys_\(pubkey)",
            "muted_threads_\(pubkey)",
            "mute_list_updated_at_\(pubkey)",
            MuteRepository.unpublishedKey(pubkey),
            // Safety: filter prefs and spam safelist
            "spam_filter_enabled_\(pubkey)",
            "wot_filter_enabled_\(pubkey)",
            "spam_safelist_\(pubkey)",
            // Safety: cached extended-network qualified set
            "wot_qualified_\(pubkey)"
        ]
        // What goes with the follow list and the mute list above.
        + [CheckedMark.key(3, pubkey), CheckedMark.key(Nip51Mute.kindMuteList, pubkey)]
        + ["follow_pubkeys_", "muted_words_", "blocked_pubkeys_", "muted_threads_"].map { CheckedMark.oldKey($0 + pubkey) }
        for key in keys {
            UserDefaults.standard.removeObject(forKey: key)
        }
        FollowsCache.shared.invalidate(pubkey: pubkey)
    }

    static func isOnboardingComplete(pubkey: String) -> Bool {
        UserDefaults.standard.bool(forKey: "onboarding_done_\(pubkey)")
    }

    static func markOnboardingComplete(pubkey: String) {
        UserDefaults.standard.set(true, forKey: "onboarding_done_\(pubkey)")
    }

    // MARK: - Private

    private static func saveToKeychain(_ keypair: Keypair, account: String) {
        guard let data = "\(keypair.privkey):\(keypair.pubkey)".data(using: .utf8) else { return }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)
        var add = query
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        SecItemAdd(add as CFDictionary, nil)
    }

    private static func loadFromKeychain(account: String) -> Keypair? {
        let (status, data) = readKeychain(account: account)
        return status == errSecSuccess ? data.flatMap({ parse($0) }) : nil
    }

    private static func readKeychain(account: String) -> (OSStatus, Data?) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        return (status, result as? Data)
    }

    private static func parse(_ data: Data) -> Keypair? {
        guard let str = String(data: data, encoding: .utf8) else { return nil }
        // `omittingEmptySubsequences: false` is load-bearing here — watch-only
        // accounts are persisted with an empty privkey, so the stored data is
        // `":<pubkey>"`. The default `split` drops the leading empty substring,
        // returns 1 part, and we'd hand back nil — making watch-only accounts
        // unswitchable from the sidebar picker.
        let parts = str.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 2 else { return nil }
        return Keypair(privkey: parts[0], pubkey: parts[1])
    }

    private static func deleteFromKeychain(account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)
    }

    static func registerInAccountList(_ pubkey: String) { addToAccountList(pubkey) }

    private static func addToAccountList(_ pubkey: String) {
        var list = accounts()
        if !list.contains(pubkey) {
            list.append(pubkey)
        }
        UserDefaults.standard.set(list, forKey: "wisp_accounts")
    }

    /// Move an account one position earlier (offset -1) or later (offset +1)
    /// in the persisted account list. No-op if already at that end.
    static func moveAccount(pubkey: String, offset: Int) {
        var list = accounts()
        guard let index = list.firstIndex(of: pubkey) else { return }
        let target = index + offset
        guard target >= 0, target < list.count else { return }
        list.remove(at: index)
        list.insert(pubkey, at: target)
        UserDefaults.standard.set(list, forKey: "wisp_accounts")
    }
}
