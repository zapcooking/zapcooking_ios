import Foundation

/// The site's block lists, as recipe comments use them: by comment id and by author. The
/// last good copy is kept on the phone, so what was removed stays removed when the site
/// can't be reached.
@MainActor
final class CommentBlockList {
    static let shared = CommentBlockList(fetch: { try await ZapCookingApi.getBlockLists() })

    private(set) var blocked: RecipeComments.Blocked

    private let defaults: UserDefaults
    private let fetch: () async throws -> ZapCookingBlockLists
    private let now: () -> TimeInterval
    private var fetchedAt: TimeInterval?
    private var fetching: Task<Void, Never>?

    private static let authorsKey = "recipe_comments_blocked_authors"
    private static let idsKey = "recipe_comments_blocked_ids"
    private static let fresh: TimeInterval = 60

    init(
        defaults: UserDefaults = .standard,
        now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        fetch: @escaping () async throws -> ZapCookingBlockLists
    ) {
        self.defaults = defaults
        self.now = now
        self.fetch = fetch
        blocked = RecipeComments.Blocked(
            authors: Set(defaults.stringArray(forKey: Self.authorsKey) ?? []),
            ids: Set(defaults.stringArray(forKey: Self.idsKey) ?? [])
        )
    }

    /// Gets the lists again unless they're under a minute old. When that fails, the last
    /// good copy stays.
    func refresh() async {
        if let fetchedAt, now() - fetchedAt < Self.fresh { return }
        // Not part of the caller's task: another recipe may be waiting for the same answer.
        let task = fetching ?? Task { await load() }
        fetching = task
        await task.value
    }

    private func load() async {
        defer { fetching = nil }
        guard let lists = try? await fetch() else { return }
        fetchedAt = now()
        let new = RecipeComments.Blocked(
            authors: Set(lists.blockedPubkeys.map { $0.lowercased() }),
            ids: Set(lists.blockedEventIds.map { $0.lowercased() })
        )
        guard new != blocked else { return }
        blocked = new
        defaults.set(new.authors.sorted(), forKey: Self.authorsKey)
        defaults.set(new.ids.sorted(), forKey: Self.idsKey)
    }
}
