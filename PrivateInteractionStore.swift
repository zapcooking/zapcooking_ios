import Foundation
import Observation

/// Which private replies and reactions the open account may see: the ones it sent, and the ones
/// it received. All accounts share the saved posts, so `EventStore` asks here for each one it reads.
///
/// One whose receiver isn't known stays hidden until an account's inbox delivers it again, which
/// happens at every start. Nothing is deleted for it. This only decides what is shown: that
/// nothing about a private post goes out publicly is up to `PrivateInteractionStore.isPrivate`,
/// which doesn't ask whose it is.
nonisolated final class PrivatePostAccess: @unchecked Sendable {
    static let shared = PrivatePostAccess()

    /// What a private post can be: a reply, a comment or a reaction. A saved one without a
    /// signature is private.
    static let kinds = [1, Nip22.kindComment, Nip25.kindReaction]

    private let lock = NSLock()
    private var account = ""
    private var ids: Set<String> = []

    func open(account: String, ids: Set<String>) {
        lock.withLock { (self.account, self.ids) = (account, ids) }
    }

    func add(_ id: String, for account: String) {
        lock.withLock { if account == self.account { _ = ids.insert(id) } }
    }

    func mayShow(_ event: NostrEvent) -> Bool {
        guard event.sig.isEmpty, Self.kinds.contains(event.kind) else { return true }
        return lock.withLock { !account.isEmpty && (event.pubkey == account || ids.contains(event.id)) }
    }
}

/// Ids of private replies and reactions (gift-wrapped rumors shown as ordinary posts).
///
/// The saved posts are shared by every account on this phone, so this is too: it holds the
/// marks of all accounts, plus the saved posts that have no signature. Each account's marks
/// are kept in UserDefaults, so they're known at a cold start before anything is fetched.
///
/// Every function that publishes or asks relays about a post checks here, not only the
/// buttons. Use `isPrivate` where something is sent, `contains` where something is drawn.
@MainActor
@Observable
final class PrivateInteractionStore {
    static let shared = PrivateInteractionStore(access: .shared)

    private(set) var privateEventIds: Set<String> = []

    /// The active account's own marks, the ones written under its key.
    @ObservationIgnored private var activeIds: Set<String> = []
    @ObservationIgnored private var activePubkey: String = ""
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let store: EventStore
    @ObservationIgnored private let access: PrivatePostAccess
    @ObservationIgnored private var readSaved = false

    private static let prefix = "private_event_ids_"
    private var key: String { Self.prefix + activePubkey }

    init(defaults: UserDefaults = .standard, store: EventStore = .shared, access: PrivatePostAccess = PrivatePostAccess()) {
        self.defaults = defaults
        self.store = store
        self.access = access
    }

    func bind(activePubkey: String) {
        if activePubkey != self.activePubkey {
            self.activePubkey = activePubkey
            activeIds = Set(defaults.stringArray(forKey: key) ?? [])
            access.open(account: activePubkey, ids: activeIds)
            var all = privateEventIds
            for (name, value) in defaults.dictionaryRepresentation() where name.hasPrefix(Self.prefix) {
                all.formUnion(value as? [String] ?? [])
            }
            if all != privateEventIds { privateEventIds = all }
        }
        if !readSaved {
            readSaved = true
            Task { await readSavedPosts() }
        }
    }

    /// Adds the saved private posts that no account has a mark for.
    func readSavedPosts() async {
        let saved = await store.unsignedPostIds()
        if !saved.isSubset(of: privateEventIds) { privateEventIds.formUnion(saved) }
    }

    /// `account` sent or received it, so it may see it. That needn't be the open account: a
    /// reply can still be on its way when the member switches.
    /// - Returns: True when it wasn't marked before, for any account.
    @discardableResult
    func markPrivate(_ id: String, for account: String) -> Bool {
        guard !id.isEmpty else { return false }
        if account == activePubkey {
            if activeIds.insert(id).inserted, !account.isEmpty {
                defaults.set(Array(activeIds), forKey: key)
                access.add(id, for: account)
            }
        } else if !account.isEmpty {
            let saved = defaults.stringArray(forKey: Self.prefix + account) ?? []
            if !saved.contains(id) { defaults.set(saved + [id], forKey: Self.prefix + account) }
        }
        return rememberIsPrivate(id)
    }

    /// Keeps every account from sending anything about it. Doesn't say whose it is.
    @discardableResult
    func rememberIsPrivate(_ id: String) -> Bool {
        guard !id.isEmpty else { return false }
        guard !privateEventIds.contains(id) else { return false }
        privateEventIds.insert(id)
        return true
    }

    func contains(_ id: String) -> Bool {
        privateEventIds.contains(id)
    }

    /// The check before anything is sent. It also looks at the saved post, for the moments
    /// before `readSavedPosts` is done. Never goes by the signature of an event in hand:
    /// drafts, pending posts and stand-ins for a thread's root have an empty one too.
    func isPrivate(_ id: String) async -> Bool {
        if contains(id) { return true }
        guard await store.isUnsignedPost(id) else { return false }
        rememberIsPrivate(id) // not a mark: it may belong to another account
        return true
    }
}

extension NostrFilter {
    /// This request without the ids of private posts. Relays are never asked about those: a
    /// request names them, and no relay has them. Nil when nothing is left to ask for.
    @MainActor
    func withoutPrivatePosts(_ store: PrivateInteractionStore = .shared) -> NostrFilter? {
        guard !store.privateEventIds.isEmpty else { return self }
        var filter = self
        let lists: [WritableKeyPath<NostrFilter, [String]?>] = [\.ids, \.eTags, \.qTags, \.capitalETags]
        for list in lists {
            guard let asked = filter[keyPath: list] else { continue }
            let rest = asked.filter { !store.contains($0) }
            guard rest.count != asked.count else { continue }
            if rest.isEmpty { return nil }
            filter[keyPath: list] = rest
        }
        return filter
    }
}
