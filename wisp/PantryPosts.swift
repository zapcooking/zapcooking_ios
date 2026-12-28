import Foundation

/// Which posts came only from the Pantry, the members' relay. They stay there: a repost or a
/// broadcast would make them public. A post whose source isn't known isn't one of them.
///
/// `RelayPool` tells it about every copy. A copy only counts when its text belongs to its id.
/// In memory only.
nonisolated final class PantryPosts: @unchecked Sendable {
    static let shared = PantryPosts()

    /// Said when a repost or broadcast is refused.
    static let stays = "This post is only in the Pantry, so it stays there."

    /// They come by the thousands and are never shown as a post.
    private static let notPosts: Set<Int> = [0, 3, 5, 7, 1018, 9735]

    private let lock = NSLock()
    private var fromPantry: Set<String> = []
    private var fromElsewhere: Set<String> = []
    private var whenPublic: (@Sendable (String) -> Void)?

    /// `tell` gets the id of a post that was only in the Pantry until now.
    func onPublic(_ tell: @escaping @Sendable (String) -> Void) {
        lock.withLock { whenPublic = tell }
    }

    func arrived(_ event: NostrEvent, from relayUrl: String) {
        // Our feed relay passes on what it read elsewhere, so it says nothing about the source.
        guard !Self.notPosts.contains(event.kind), !FeedRelay.isFeedRelay(relayUrl) else { return }
        let pantry = RelayUrlValidator.isPrivateRelay(relayUrl)
        guard note(event, pantry), event.kind == 6 || event.kind == 16 else { return }
        // A repost can carry the whole post, so that has been where the repost was.
        if let inner = NostrEvent.fromJSON(event.content) { note(inner, pantry) }
    }

    /// - Returns: whether this is new, and genuine.
    @discardableResult
    private func note(_ event: NostrEvent, _ pantry: Bool) -> Bool {
        let id = event.id
        // Known is asked first: the check costs time, and every relay sends its own copy.
        guard !lock.withLock({ (pantry ? fromPantry : fromElsewhere).contains(id) }),
              id == NostrEvent.computeId(pubkey: event.pubkey, createdAt: event.createdAt, kind: event.kind,
                                         tags: event.tags, content: event.content) else { return false }
        let (isNew, tell) = lock.withLock { () -> (Bool, (@Sendable (String) -> Void)?) in
            if pantry { return (fromPantry.insert(id).inserted, nil) }
            let isNew = fromElsewhere.insert(id).inserted
            return (isNew, isNew && fromPantry.contains(id) ? whenPublic : nil)
        }
        tell?(id)
        return isNew
    }

    func holds(_ id: String) -> Bool {
        lock.withLock { fromPantry.contains(id) && !fromElsewhere.contains(id) }
    }

    func clear() {
        lock.withLock {
            fromPantry = []
            fromElsewhere = []
        }
    }
}

/// Posts that were only seen in the Pantry. They aren't saved, because what is saved doesn't
/// say where it came from. Until the app closes they are here, and `EventStore` reads them along with the saved ones. It also decides which of them
/// are saved after all.
nonisolated final class UnsavedPosts: @unchecked Sendable {
    private let lock = NSLock()
    private var posts: [String: NostrEvent] = [:]

    var all: [NostrEvent] { lock.withLock { Array(posts.values) } }

    subscript(id: String) -> NostrEvent? { lock.withLock { posts[id] } }

    func hold(_ event: NostrEvent) { lock.withLock { posts[event.id] = event } }

    @discardableResult
    func remove(_ id: String) -> NostrEvent? { lock.withLock { posts.removeValue(forKey: id) } }

    func remove(where matches: (NostrEvent) -> Bool) {
        lock.withLock { posts = posts.filter { !matches($0.value) } }
    }

    /// `saved` with the ones from here that belong with them, newest first.
    func added(to saved: [NostrEvent], limit: Int = .max, where belongs: (NostrEvent) -> Bool) -> [NostrEvent] {
        let ids = Set(saved.map(\.id))
        let more = all.filter { !ids.contains($0.id) && belongs($0) }
        guard !more.isEmpty else { return saved }
        return Array((saved + more).sorted { $0.createdAt > $1.createdAt }.prefix(limit))
    }

    /// The date of the oldest one from `since` on by one of `authors`. A feed has to ask from there again.
    func oldest(since: Int, by authors: Set<String>) -> Int? {
        all.filter { $0.createdAt >= since && authors.contains($0.pubkey) }.map(\.createdAt).min()
    }
}

/// What stays on this phone wherever it came from: the member's own posts, what is in their
/// lists, and their saved recipes. The lists are on the main actor and `EventStore` isn't, so they
/// put a copy here whenever they change.
nonisolated final class KeptPosts: @unchecked Sendable {
    static let shared = KeptPosts()

    private let lock = NSLock()
    private let defaults: UserDefaults
    private var notes: Set<String> = []
    private var hasUnreadList = false
    private var recipes: Set<String> = []
    private var recipesKnown = false
    private var whenChanged: (@Sendable () -> Void)?

    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    func onChange(_ tell: @escaping @Sendable () -> Void) {
        lock.withLock { whenChanged = tell }
    }

    /// - Parameter hasUnreadList: a list has a private part that couldn't be read.
    func setNotes(_ ids: Set<String>, hasUnreadList: Bool) {
        lock.withLock {
            notes = ids
            self.hasUnreadList = hasUnreadList
            return whenChanged
        }?()
    }

    /// - Parameter known: `addresses` can be relied on. Without that, one that isn't there may be missing.
    func setRecipes(_ addresses: Set<String>, known: Bool) {
        lock.withLock {
            recipes = addresses
            recipesKnown = known
            return whenChanged
        }?()
    }

    /// Nil when it can't be told yet.
    func has(_ event: NostrEvent) -> Bool? {
        // Every account on this phone (`NostrKey.accounts`): they share what is saved.
        if defaults.stringArray(forKey: "wisp_accounts")?.contains(event.pubkey) == true { return true }
        let address = event.kind == 30023 ? event.tags.first { $0.count >= 2 && $0[0] == "d" }.map {
            "\(event.kind):\(event.pubkey):\($0[1].trimmingCharacters(in: .whitespacesAndNewlines))"
        } : nil
        return lock.withLock {
            if hasUnreadList || notes.contains(event.id) { return true }
            guard let address else { return false }
            return recipes.contains(address) ? true : recipesKnown ? false : nil
        }
    }
}
