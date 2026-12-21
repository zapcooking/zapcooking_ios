import Foundation

/// Which stretches of the catalog this phone has fetched, so recipes between the
/// newest page and older stored ones aren't skipped.
///
/// What is stored can't say that: a recipe opened from a link, or a catalog from
/// last week, leaves unfetched recipes above it. Saved after every page, so a fill
/// that stops partway carries on from there, even after the app is closed.
nonisolated struct RecipeFeedCoverage: Codable, Equatable {
    /// `created_at` from `top` down to `bottom`, both included.
    struct Span: Codable, Equatable {
        var top: Int
        var bottom: Int
    }

    /// How long a finished catalog is trusted. Looking again finds recipes from a
    /// relay that didn't answer, or that reached a relay late.
    static let trustedFor = 7 * 86_400
    /// The same after a page that may have missed some. Not every launch: a relay can stay down.
    static let doubtedFor = 3_600

    /// Newest first. Two spans never touch: between them is a gap.
    private(set) var spans: [Span] = []
    /// When the whole catalog was first covered. Nil until then.
    private(set) var completedAt: Int?
    /// When a page first came back short while a relay was silent, so it may have missed some.
    private(set) var doubtedAt: Int?

    /// Where the next older page starts. Below it is a gap, or nothing fetched yet.
    var reached: Int? { spans.first?.bottom }

    /// No gap between now and `floor`, the oldest stored recipe.
    func isComplete(downTo floor: Int?) -> Bool {
        guard spans.count == 1, let reached else { return false }
        return reached <= floor ?? .max
    }

    /// `until` is inclusive, so the page after a span starts where it ends and joins it.
    mutating func add(top: Int, bottom: Int) {
        var added = Span(top: max(top, bottom), bottom: bottom)
        var apart: [Span] = []
        for span in spans {
            if span.bottom <= added.top, added.bottom <= span.top {
                added = Span(top: max(added.top, span.top), bottom: min(added.bottom, span.bottom))
            } else {
                apart.append(span)
            }
        }
        spans = (apart + [added]).sorted { $0.top > $1.top }
    }

    /// Nothing older than `floor` is stored any more, so it has to be fetched again.
    mutating func forget(olderThan floor: Int) {
        spans = spans.filter { $0.top >= floor }.map { Span(top: $0.top, bottom: max($0.bottom, floor)) }
    }

    /// A fill got all the way down.
    mutating func completed(at now: Int) {
        completedAt = completedAt ?? now
    }

    /// Some of what this covers may have been missed.
    mutating func doubted(at now: Int) {
        doubtedAt = doubtedAt ?? now
    }

    // MARK: - Saving

    static let key = "recipe_feed_coverage"
    /// Set when the store deletes old events: nothing before this date can be relied on.
    static let prunedKey = "recipe_feed_pruned_before"

    /// What was saved, less whatever is no longer stored. `oldestStored` is nil when
    /// no recipes are.
    static func load(from defaults: UserDefaults?, oldestStored: Int?, now: Int) -> RecipeFeedCoverage {
        guard let oldestStored, let data = defaults?.data(forKey: key),
              var saved = try? JSONDecoder().decode(RecipeFeedCoverage.self, from: data)
        else { return RecipeFeedCoverage() }
        if let completedAt = saved.completedAt, now - completedAt > trustedFor { return RecipeFeedCoverage() }
        if let doubtedAt = saved.doubtedAt, now - doubtedAt > doubtedFor { return RecipeFeedCoverage() }
        saved.forget(olderThan: floor(in: defaults, oldestStored: oldestStored))
        return saved
    }

    /// How far down a fill goes.
    static func floor(in defaults: UserDefaults?, oldestStored: Int) -> Int {
        max(oldestStored, defaults?.integer(forKey: prunedKey) ?? 0)
    }

    func save(to defaults: UserDefaults?) {
        defaults?.set(try? JSONEncoder().encode(self), forKey: Self.key)
    }
}
