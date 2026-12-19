import Foundation

/// The newest record seen for each week, so a week can be read offline. Holds the
/// signed event exactly as relays have it, still encrypted.
enum MealPlanDeviceCopy {

    /// Ends in the pubkey, so `AccountDeletion.sweepDefaults` removes it too.
    nonisolated static func key(_ pubkey: String) -> String { "mealplan_records_\(pubkey)" }

    static func load(_ pubkey: String, defaults: UserDefaults = .standard) -> [String: NostrEvent] {
        let events = (defaults.stringArray(forKey: key(pubkey)) ?? []).compactMap(NostrEvent.fromJSON)
        return PlannerLogic.newestPerWeek(events.filter { $0.pubkey == pubkey })
    }

    /// Keeps whichever is newer. Pass only records that came from a relay, or that
    /// a relay accepted.
    static func keep(_ event: NostrEvent, defaults: UserDefaults = .standard) {
        guard let week = MealPlanEvents.weekId(of: event) else { return }
        var records = load(event.pubkey, defaults: defaults)
        guard PlannerLogic.isNewer(event, than: records[week]) else { return }
        records[week] = event
        defaults.set(records.values.map { $0.toJSON() }, forKey: key(event.pubkey))
    }
}
