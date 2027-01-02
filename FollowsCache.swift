import Foundation

/// Process-wide memoized accessor for the per-account follow list.
///
/// Without this, every view model that touches follows
/// (`FeedViewModel`, `NotificationsViewModel`, `ThreadViewModel`,
/// `ProfileViewModel`, `SocialGraphRepository`, `MentionSearch`,
/// `FollowSender`, `SearchViewModel`, `ExtendedNetworkRepository`,
/// `AddToPeopleListPickerSheet`) goes back to UserDefaults on cold start.
/// For a 500+-follow user that's 10× plist deserializations of the same
/// 500-string array. Cache once per pubkey; UserDefaults reads only happen
/// on first access or after `update`.
///
/// Thread-safe via an internal lock so non-MainActor callers (actor
/// `ExtendedNetworkRepository`, async `FollowSender`) can use it directly.
nonisolated final class FollowsCache: @unchecked Sendable {
    nonisolated static let shared = FollowsCache()

    private let lock = NSLock()
    private var byPubkey: [String: [String]] = [:]
    private var setByPubkey: [String: Set<String>] = [:]
    /// `created_at` of the kind-3 that produced the stored follow set, per
    /// pubkey. Used by `reconcile` to refuse a stale relay copy. 0 means
    /// "unknown", also for a set saved without checking its kind-3
    /// (`CheckedMark`); in that case any checked copy may replace it.
    private var createdAtByPubkey: [String: Int] = [:]

    private init() {}

    nonisolated private static func key(for pubkey: String) -> String {
        "follow_pubkeys_\(pubkey)"
    }

    nonisolated private static func createdAtKey(for pubkey: String) -> String {
        "follow_pubkeys_ts_\(pubkey)"
    }

    nonisolated private static func savedCreatedAt(for pubkey: String) -> Int {
        CheckedMark.date(3, pubkey, saved: UserDefaults.standard.integer(forKey: createdAtKey(for: pubkey)))
    }

    /// Returns the follow array for `pubkey`, loading from UserDefaults on
    /// first access. The returned array preserves insertion order.
    nonisolated func follows(for pubkey: String) -> [String] {
        lock.lock()
        if let cached = byPubkey[pubkey] {
            lock.unlock()
            return cached
        }
        lock.unlock()
        let arr = UserDefaults.standard.stringArray(forKey: Self.key(for: pubkey)) ?? []
        let set = Set(arr)
        lock.lock()
        byPubkey[pubkey] = arr
        setByPubkey[pubkey] = set
        lock.unlock()
        return arr
    }

    /// Set-form for membership tests. Same caching, no extra UserDefaults hit.
    nonisolated func followsSet(for pubkey: String) -> Set<String> {
        lock.lock()
        if let cached = setByPubkey[pubkey] {
            lock.unlock()
            return cached
        }
        lock.unlock()
        _ = follows(for: pubkey)
        lock.lock()
        let s = setByPubkey[pubkey] ?? []
        lock.unlock()
        return s
    }

    /// `created_at` of the kind-3 that produced the stored follow set, or 0 if
    /// unknown. Loads from UserDefaults on first access (mirrors `follows`).
    nonisolated func storedCreatedAt(for pubkey: String) -> Int {
        lock.lock()
        if let cached = createdAtByPubkey[pubkey] {
            lock.unlock()
            return cached
        }
        lock.unlock()
        let ts = Self.savedCreatedAt(for: pubkey)
        lock.lock()
        createdAtByPubkey[pubkey] = ts
        lock.unlock()
        return ts
    }

    /// The date of a set that was saved without checking its kind-3, 0 when it has none. Nil when
    /// there's no such set.
    nonisolated func uncheckedDate(for pubkey: String) -> Int? {
        guard storedCreatedAt(for: pubkey) == 0 else { return nil }
        let date = UserDefaults.standard.integer(forKey: Self.createdAtKey(for: pubkey))
        return date > 0 || !follows(for: pubkey).isEmpty ? date : nil
    }

    /// Runs `body` only while the stored follow list is still the one whose
    /// kind-3 had `created_at` == `stamp`, holding the lock `update` takes, so
    /// a list replaced concurrently can't slip in between the check and the
    /// write. Returns whether `body` ran. Keep `body` short; it must not call
    /// back into this cache.
    @discardableResult
    nonisolated func ifFollowListUnchanged(pubkey: String, stamp: Int, _ body: () -> Void) -> Bool {
        _ = storedCreatedAt(for: pubkey)   // load before taking the lock
        lock.lock()
        defer { lock.unlock() }
        let current = createdAtByPubkey[pubkey]
            ?? Self.savedCreatedAt(for: pubkey)
        guard current == stamp else { return false }
        body()
        return true
    }

    /// Persist a new follow list. Updates the in-memory cache *and*
    /// UserDefaults so callers reading via the legacy key still see the
    /// fresh value. `createdAt` is the `created_at` of the kind-3 this set
    /// came from (the just-published event for local edits) — stored so
    /// `reconcile` can tell a fresher relay copy from a stale one. That kind-3
    /// must be one the account signed: the next follow signs what's saved here.
    nonisolated func update(pubkey: String, follows: [String], createdAt: Int) {
        let set = Set(follows)
        if storedCreatedAt(for: pubkey) == 0 { CheckedMark.keepOld(Self.key(for: pubkey)) }
        _ = followsSet(for: pubkey)   // load the stored set before comparing
        lock.lock()
        // A different follow set means the Follows feed's sync point no
        // longer describes it (a new follow's older notes were never asked
        // for): drop it so the next load reaches back the default window.
        // Under the lock, with the replacement, so a load settling for the
        // old list (`ifFollowListUnchanged`) can't write between the two.
        if setByPubkey[pubkey] != set { FollowsSyncCursor.clear(pubkey: pubkey) }
        byPubkey[pubkey] = follows
        setByPubkey[pubkey] = set
        createdAtByPubkey[pubkey] = createdAt
        lock.unlock()
        UserDefaults.standard.set(follows, forKey: Self.key(for: pubkey))
        UserDefaults.standard.set(createdAt, forKey: Self.createdAtKey(for: pubkey))
        CheckedMark.set(3, pubkey, date: createdAt)
        // Notify avatar follow-status badges (and anything else tracking the
        // follow set) to re-query. `update` is `nonisolated` and may run off
        // the main thread; post on the main actor so observers (which mutate
        // SwiftUI state) fire on main, and because the `Notification.Name`
        // extension is main-actor isolated under default isolation.
        Task { @MainActor in
            NotificationCenter.default.post(name: .followsDidChange, object: nil)
        }
    }

    /// Adopt a follow set fetched from relays ONLY if its kind-3 is strictly
    /// newer than the one that produced the currently-stored set. This is the
    /// reconciliation the local cache previously lacked: the cache was only
    /// ever written at onboarding and on in-app follow/unfollow, so a follow
    /// list edited in another client (e.g. trimmed via an external tool) was
    /// never reflected locally — and the next in-app edit republished the
    /// stale set, clobbering the change. Gating on `created_at` lets an
    /// out-of-band change (which carries a newer timestamp) replace the frozen
    /// snapshot while refusing a stale relay copy that would undo a fresher
    /// local edit. Returns true if it replaced the stored set.
    /// Ignores an event that isn't `pubkey`'s own signed kind-3. `certain` when it comes from
    /// `OwnEventReader`: only that may replace an unchecked set with an older one.
    @discardableResult
    nonisolated func reconcile(pubkey: String, with event: NostrEvent, certain: Bool = false) -> Bool {
        guard event.kind == 3, event.pubkey == pubkey, event.createdAt > storedCreatedAt(for: pubkey),
              certain || CheckedMark.quickReadMayUse(event, saved: UserDefaults.standard.integer(forKey: Self.createdAtKey(for: pubkey))),
              event.hasValidSignature() else { return false }
        update(pubkey: pubkey, follows: Self.follows(in: event), createdAt: event.createdAt)
        return true
    }

    nonisolated static func follows(in event: NostrEvent) -> [String] {
        event.tags.compactMap { $0.count >= 2 && $0[0] == "p" ? $0[1] : nil }
    }

    /// Drop the cache entry for `pubkey`. Called from `NostrKey.deleteAccount`.
    nonisolated func invalidate(pubkey: String) {
        lock.lock()
        byPubkey.removeValue(forKey: pubkey)
        setByPubkey.removeValue(forKey: pubkey)
        createdAtByPubkey.removeValue(forKey: pubkey)
        lock.unlock()
    }
}
