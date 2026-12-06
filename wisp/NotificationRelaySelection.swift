import Foundation

/// Which relays the notification subscriptions and backfill dial.
nonisolated enum NotificationRelaySelection {

    /// Too many concurrent sockets slows first-event latency on iOS; about
    /// ten relays gives strong coverage without thrashing.
    static let cap = 10

    /// The user's read relays first, then the top scored relays, then the
    /// fallbacks, each in the order given; a relay named twice keeps its
    /// first place; then the first `cap`.
    ///
    /// Read relays lead because that is where others are told to send
    /// (NIP-65): a scored or fallback relay is only ever kept once every read
    /// relay is in. The result depends on nothing but the arguments, so the
    /// same relay lists give the same set on every launch. The code this
    /// replaces pooled all three in a `Set` and took ten in hash order, which
    /// could drop a read relay in favour of a fallback, differently each run.
    static func selectNotifRelays(read: [String], scored: [String], fallback: [String], cap: Int) -> [String] {
        guard cap > 0 else { return [] }
        var seen = Set<String>()
        var chosen: [String] = []
        for url in read + scored + fallback where !url.isEmpty {
            guard seen.insert(url).inserted else { continue }
            chosen.append(url)
            if chosen.count == cap { break }
        }
        return chosen
    }
}
