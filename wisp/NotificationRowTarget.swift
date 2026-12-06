import Foundation

/// What a reaction / repost / zap row shows under itself, and so what a tap
/// on it opens.
///
/// A row can carry two pointers at my work: `referencedCoordinate`
/// (`kind:pubkey:d`, mine by construction — only my key publishes there) and
/// `referencedEventId`. When ownership came from the coordinate, the id
/// beside it was never checked: it is whatever the sender put in the `e`
/// tag. It may be an old version of the recipe, or an event that is not
/// mine at all. So the coordinate wins, and it opens the current version.
nonisolated enum NotificationRowTarget: Equatable {
    /// Fetch the current version at this coordinate and show its card.
    case coordinate(kind: Int, author: String, dTag: String)
    /// Show the event with this id.
    case event(id: String)
    /// Nothing to show.
    case none

    /// Addressable kinds that have a card which loads from a coordinate:
    /// recipes / articles and the two addressable video kinds.
    static func hasCoordinateCard(kind: Int) -> Bool {
        kind == 30023 || kind == 34235 || kind == 34236
    }

    /// - Parameter isKnownOwnId: whether an event id is one of mine by the
    ///   app's own record (`selfEventIds`), not by the sender's say-so.
    static func resolve(
        eventId: String,
        coordinate: String?,
        isKnownOwnId: (String) -> Bool
    ) -> NotificationRowTarget {
        guard let coordinate, let parsed = parse(coordinate) else {
            // No coordinate: the id is what made this row mine.
            return eventId.isEmpty ? .none : .event(id: eventId)
        }
        if hasCoordinateCard(kind: parsed.kind) {
            return .coordinate(kind: parsed.kind, author: parsed.author, dTag: parsed.dTag)
        }
        // A coordinate with no card of its own (a list, a live stream). The
        // id beside it is shown only when the app knows it is mine.
        if !eventId.isEmpty, isKnownOwnId(eventId) { return .event(id: eventId) }
        return .none
    }

    /// `<kind>:<64-hex pubkey>:<d>`. The `d` part may itself hold colons.
    static func parse(_ coordinate: String) -> (kind: Int, author: String, dTag: String)? {
        let parts = coordinate.split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false)
        guard parts.count == 3, let kind = Int(parts[0]),
              parts[1].count == 64, parts[1].allSatisfy(\.isHexDigit) else { return nil }
        return (kind, parts[1].lowercased(), String(parts[2]))
    }
}
