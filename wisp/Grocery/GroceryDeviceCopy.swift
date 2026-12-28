import Foundation

/// One account's lists as relays have them, so they can be read offline. Holds signed
/// events, still encrypted, and the dates of the cook's deletions, so a relay that
/// missed one can't bring a list back.
nonisolated struct GroceryDeviceCopy {

    /// By list id.
    private(set) var records: [String: NostrEvent] = [:]
    private(set) var deletedAt: [String: Int] = [:]

    /// Keeps whichever is newer. Pass only records that came from a relay, or that a
    /// relay accepted. False when nothing changed.
    @discardableResult
    mutating func keep(_ event: NostrEvent) -> Bool {
        guard let id = GroceryEvents.listId(of: event), !isDeleted(id, at: event.createdAt),
              PlannerLogic.isNewer(event, than: records[id]) else { return false }
        records[id] = event
        return true
    }

    /// Remembers a deletion, and drops the versions it covers. False when nothing changed.
    @discardableResult
    mutating func delete(_ id: String, at date: Int) -> Bool {
        guard date > deletedAt[id] ?? .min else { return false }
        deletedAt[id] = date
        if let record = records[id], record.createdAt <= date { records[id] = nil }
        return true
    }

    /// Is a version with this date deleted? A deletion covers every version up to its own date.
    func isDeleted(_ id: String, at date: Int) -> Bool { deletedAt[id].map { date <= $0 } ?? false }
}

extension GroceryDeviceCopy {

    /// Both end in the pubkey, so `AccountDeletion.sweepDefaults` removes them too.
    nonisolated static func recordsKey(_ pubkey: String) -> String { "grocery_records_\(pubkey)" }
    nonisolated static func deletionsKey(_ pubkey: String) -> String { "grocery_deletions_\(pubkey)" }

    static func load(_ pubkey: String, defaults: UserDefaults = .standard) -> GroceryDeviceCopy {
        var copy = GroceryDeviceCopy()
        for (id, date) in defaults.dictionary(forKey: deletionsKey(pubkey)) ?? [:] {
            if let date = date as? Int { copy.delete(id, at: date) }
        }
        for event in (defaults.stringArray(forKey: recordsKey(pubkey)) ?? []).compactMap(NostrEvent.fromJSON)
        where event.pubkey == pubkey { copy.keep(event) }
        return copy
    }

    func save(_ pubkey: String, defaults: UserDefaults = .standard) {
        defaults.set(records.values.map { $0.toJSON() }, forKey: Self.recordsKey(pubkey))
        defaults.set(deletedAt, forKey: Self.deletionsKey(pubkey))
    }
}
