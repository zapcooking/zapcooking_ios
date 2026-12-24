import Foundation

/// What a fetch found for one week.
nonisolated enum MealPlanFetchResult {
    case found(MealPlan, NostrEvent)
    case decryptFailed(String)
    /// Enough relays confirmed that no plan exists.
    case absent
    /// The read wasn't complete. Carries the newest plan found, if any. Android
    /// uses null for this and for `absent`, so there a week that didn't load looks
    /// empty, and the next edit can replace the real one.
    case notConfirmed(MealPlan?)
}

/// State of one week on screen. No state at all (nil) means not loaded.
nonisolated enum PlannerWeekState: Equatable {
    case loading
    /// No plan exists for this week; an editable blank one.
    case empty(MealPlan)
    case loaded(MealPlan)
    case decryptFailed(String)
    /// The read wasn't complete, so a newer version may exist.
    case notConfirmed(MealPlan?)

    /// Only a confirmed-empty or a loaded, version-1 week can be edited.
    var canMutate: Bool {
        switch self {
        case .empty: return true
        case .loaded(let plan): return !plan.isReadOnly
        case .loading, .decryptFailed, .notConfirmed: return false
        }
    }

    var plan: MealPlan? {
        switch self {
        case .empty(let plan), .loaded(let plan): return plan
        case .notConfirmed(let plan): return plan
        case .loading, .decryptFailed: return nil
        }
    }
}

/// Pure planner decisions, kept apart from networking so they can be tested.
/// Port of Android `mealplan/PlannerLogic.kt`.
nonisolated enum PlannerLogic {

    /// The visible week and both neighbours, fetched together.
    static func neighborhood(of weekId: String) -> [String] {
        [weekId, MealPlanWeek.previous(before: weekId), MealPlanWeek.next(after: weekId)].compactMap { $0 }
    }

    /// Weeks to fetch: valid, not loaded yet (unless `force`), and with no save
    /// pending. Refetching a week that has unsaved edits would lose them, so
    /// `force` doesn't override that.
    static func fetchTargets(_ weekIds: [String], loaded: Set<String>, dirty: Set<String>, force: Bool) -> [String] {
        weekIds.filter { MealPlanWeek.isValid($0) && (force || !loaded.contains($0)) && !dirty.contains($0) }
    }

    /// NIP-01 replacement: newer `created_at` wins, and a tie keeps the LOWEST
    /// event id, which is the version relays keep.
    static func supersedes(createdAt: Int, id: String, overCreatedAt: Int, id incumbentId: String) -> Bool {
        createdAt > overCreatedAt || (createdAt == overCreatedAt && id < incumbentId)
    }

    static func isNewer(_ event: NostrEvent, than current: NostrEvent?) -> Bool {
        guard let current else { return true }
        return supersedes(createdAt: event.createdAt, id: event.id, overCreatedAt: current.createdAt, id: current.id)
    }

    static func newest(_ events: [NostrEvent]) -> NostrEvent? {
        events.reduce(nil) { isNewer($1, than: $0) ? $1 : $0 }
    }

    /// The newest event per week. Ignores other kinds and tags. Doesn't check
    /// authors or signatures; the caller passes events it has already verified.
    static func newestPerWeek(_ events: [NostrEvent]) -> [String: NostrEvent] {
        var newest: [String: NostrEvent] = [:]
        for event in events {
            guard let weekId = MealPlanEvents.weekId(of: event) else { continue }
            if isNewer(event, than: newest[weekId]) { newest[weekId] = event }
        }
        return newest
    }

    static func weekState(_ weekId: String, _ result: MealPlanFetchResult) -> PlannerWeekState {
        switch result {
        case .found(let plan, _): return .loaded(plan)
        case .decryptFailed(let error): return .decryptFailed(error)
        case .absent: return .empty(MealPlanSchema.empty(weekId: weekId))
        case .notConfirmed(let plan): return .notConfirmed(plan)
        }
    }

    /// Relays to save to, minus `exclude`. Both sides are normalized, so casing
    /// or a trailing slash can't let an excluded relay through.
    static func writeTargets(_ relays: [String], excluding exclude: Set<String>) -> [String] {
        let excluded = Set(exclude.compactMap(RelayUrlValidator.normalize))
        return relays.filter { url in
            guard let normalized = RelayUrlValidator.normalize(url) else { return false }
            return !excluded.contains(normalized)
        }
    }
}
