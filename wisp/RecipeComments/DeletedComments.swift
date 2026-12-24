import Foundation

/// Comments their own author deleted, kept on the phone. Relays don't always send the
/// delete request again, and without it a deleted comment would come back.
///
/// Only ids: a comment's id fits one author only, and who asked was checked before adding it.
@MainActor
final class DeletedComments {
    static let shared = DeletedComments()

    /// Oldest first.
    private var ids: [String]
    private var known: Set<String>
    private let defaults: UserDefaults
    private let limit: Int

    private static let key = "recipe_comments_deleted_ids"

    init(defaults: UserDefaults = .standard, limit: Int = 5000) {
        self.defaults = defaults
        self.limit = limit
        ids = defaults.stringArray(forKey: Self.key) ?? []
        known = Set(ids)
    }

    func has(_ id: String) -> Bool { known.contains(id) }

    func add(_ new: [String]) {
        let added = new.filter { known.insert($0).inserted }
        guard !added.isEmpty else { return }
        ids += added
        if ids.count > limit {
            ids.removeFirst(ids.count - limit)
            known = Set(ids)
        }
        defaults.set(ids, forKey: Self.key)
    }
}
