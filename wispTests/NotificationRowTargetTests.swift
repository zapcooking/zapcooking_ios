import Testing
@testable import wisp

/// What a reaction / repost / zap row shows under itself and opens: the
/// coordinate of mine when there is one, never the unchecked event id that
/// came beside it.
@MainActor
struct NotificationRowTargetTests {
    private let me = String(repeating: "a", count: 64)
    private let someId = String(repeating: "b", count: 64)

    private func resolve(_ eventId: String, _ coordinate: String?, known: Set<String> = []) -> NotificationRowTarget {
        NotificationRowTarget.resolve(eventId: eventId, coordinate: coordinate,
                                      isKnownOwnId: { known.contains($0) })
    }

    /// A repost that names my recipe by coordinate and carries no id used
    /// to show nothing. It opens from the coordinate.
    @Test func coordinateOnly_opensFromTheCoordinate() {
        #expect(resolve("", "30023:\(me):pasta")
                == .coordinate(kind: 30023, author: me, dTag: "pasta"))
    }

    /// The id beside a coordinate of mine was never checked. Known or not,
    /// the row opens the current version from the coordinate.
    @Test func coordinateWithAnId_ignoresTheId() {
        let expected = NotificationRowTarget.coordinate(kind: 30023, author: me, dTag: "pasta")
        #expect(resolve(someId, "30023:\(me):pasta") == expected)
        #expect(resolve(someId, "30023:\(me):pasta", known: [someId]) == expected)
    }

    @Test func addressableVideoCoordinates_openFromTheCoordinate() {
        #expect(resolve(someId, "34235:\(me):clip") == .coordinate(kind: 34235, author: me, dTag: "clip"))
        #expect(resolve("", "34236:\(me):short") == .coordinate(kind: 34236, author: me, dTag: "short"))
    }

    /// A coordinate with no card of its own (a live stream, a list): the id
    /// is shown only when the app itself knows it is mine.
    @Test func coordinateWithoutACard_showsTheIdOnlyWhenItIsKnownToBeMine() {
        #expect(resolve(someId, "30311:\(me):stream") == .none)
        #expect(resolve(someId, "30311:\(me):stream", known: [someId]) == .event(id: someId))
        #expect(resolve("", "30311:\(me):stream") == .none)
    }

    /// No coordinate: the id is what made the row mine, as before.
    @Test func noCoordinate_showsTheEvent() {
        #expect(resolve(someId, nil) == .event(id: someId))
        #expect(resolve("", nil) == .none)
    }

    /// A string that is not a coordinate does not hide the event.
    @Test func malformedCoordinate_fallsBackToTheEvent() {
        for bad in ["", "pasta", "30023:\(me)", "x:\(me):pasta", "30023:nothex:pasta"] {
            #expect(resolve(someId, bad) == .event(id: someId), "coordinate \(bad)")
        }
    }

    /// Real d-tags carry colons, parentheses and slashes.
    @Test func parse_keepsTheWholeDTag() throws {
        let parsed = try #require(NotificationRowTarget.parse("30023:\(me):tuscan-peposo-(stew):v2/final"))
        #expect(parsed.kind == 30023)
        #expect(parsed.author == me)
        #expect(parsed.dTag == "tuscan-peposo-(stew):v2/final")
        #expect(NotificationRowTarget.parse("30023:\(me):")?.dTag == "")
    }
}
