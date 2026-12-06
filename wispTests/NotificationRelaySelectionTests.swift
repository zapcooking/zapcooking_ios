import Foundation
import Testing
@testable import wisp

/// `selectNotifRelays` decides where notifications are listened for. People
/// are told to send to the user's read relays (NIP-65), so those are the
/// relays that must survive the cap.
///
/// The code it replaces put read, scored and fallback relays into one `Set`,
/// took ten in hash order, and sorted those. Which ten changed from launch to
/// launch, and a read relay could lose its place to a fallback.
struct NotificationRelaySelectionTests {

    private func relays(_ prefix: String, _ count: Int) -> [String] {
        (0..<count).map { "wss://\(prefix)-\($0).example" }
    }

    private let cap = NotificationRelaySelection.cap

    @Test func capIsTen() {
        #expect(NotificationRelaySelection.cap == 10)
    }

    /// The user's read relays are never dropped while a scored or fallback
    /// relay is kept. Tried with every count of read relays up to past the
    /// cap, against enough scored and fallback relays to overflow it.
    @Test func readRelays_areNeverDroppedWhileAScoredOrFallbackRelayIsKept() {
        let scored = relays("scored", 5)
        let fallback = relays("fallback", 4)
        for readCount in 0...14 {
            let read = relays("read", readCount)
            let chosen = NotificationRelaySelection.selectNotifRelays(
                read: read, scored: scored, fallback: fallback, cap: cap
            )
            let keptRead = read.filter(chosen.contains)
            let keptOther = chosen.filter { !read.contains($0) }
            #expect(chosen.count == min(cap, readCount + 9), "read \(readCount)")
            if keptRead.count < read.count {
                #expect(keptOther.isEmpty, "read \(readCount): a read relay was dropped while \(keptOther) stayed")
            }
            #expect(keptRead.count == min(cap, readCount), "read \(readCount)")
        }
    }

    /// Scored relays come before fallbacks in the same way.
    @Test func scoredRelays_areNeverDroppedWhileAFallbackIsKept() {
        let read = relays("read", 7)
        let scored = relays("scored", 5)
        let fallback = relays("fallback", 4)
        let chosen = NotificationRelaySelection.selectNotifRelays(
            read: read, scored: scored, fallback: fallback, cap: cap
        )
        #expect(chosen == read + Array(scored.prefix(3)))
    }

    /// Order is read, then scored, then fallback, each in the order given.
    @Test func order_isReadThenScoredThenFallback() {
        let chosen = NotificationRelaySelection.selectNotifRelays(
            read: ["wss://z-read.example", "wss://a-read.example"],
            scored: ["wss://m-scored.example"],
            fallback: ["wss://b-fallback.example", "wss://a-fallback.example"],
            cap: cap
        )
        #expect(chosen == [
            "wss://z-read.example", "wss://a-read.example",
            "wss://m-scored.example",
            "wss://b-fallback.example", "wss://a-fallback.example",
        ])
    }

    /// A relay named in more than one list is kept once, at its first place,
    /// and does not use up a second slot.
    @Test func duplicates_areKeptOnce_atTheirFirstPlace() {
        let chosen = NotificationRelaySelection.selectNotifRelays(
            read: ["wss://a.example", "wss://b.example", "wss://a.example"],
            scored: ["wss://b.example", "wss://c.example"],
            fallback: ["wss://c.example", "wss://a.example", "wss://d.example"],
            cap: cap
        )
        #expect(chosen == ["wss://a.example", "wss://b.example", "wss://c.example", "wss://d.example"])
    }

    /// More read relays than the cap: the first `cap`, in the user's order.
    @Test func moreReadRelaysThanTheCap_keepsTheFirstOnes() {
        let read = relays("read", 14)
        let chosen = NotificationRelaySelection.selectNotifRelays(
            read: read, scored: relays("scored", 5), fallback: relays("fallback", 4), cap: cap
        )
        #expect(chosen == Array(read.prefix(10)))
    }

    /// Same inputs, same output, every time. The inputs overflow the cap, so
    /// any dependence on hash order would show.
    @Test func result_isIdenticalAcrossRepeatedCalls() {
        let read = relays("read", 6)
        let scored = relays("scored", 5)
        let fallback = relays("fallback", 4)
        let first = NotificationRelaySelection.selectNotifRelays(
            read: read, scored: scored, fallback: fallback, cap: cap
        )
        for _ in 0..<200 {
            let again = NotificationRelaySelection.selectNotifRelays(
                read: read, scored: scored, fallback: fallback, cap: cap
            )
            #expect(again == first)
        }
        // And it is the one answer the rule allows, so it is also the same
        // in the next process, where a Set's order would differ.
        #expect(first == read + Array(scored.prefix(4)))
    }

    @Test func emptyAndDegenerateInputs() {
        let fallback = relays("fallback", 4)
        #expect(NotificationRelaySelection.selectNotifRelays(read: [], scored: [], fallback: fallback, cap: cap) == fallback)
        #expect(NotificationRelaySelection.selectNotifRelays(read: [], scored: [], fallback: [], cap: cap).isEmpty)
        #expect(NotificationRelaySelection.selectNotifRelays(read: fallback, scored: [], fallback: [], cap: 0).isEmpty)
        #expect(NotificationRelaySelection.selectNotifRelays(read: ["", "wss://a.example"], scored: [""], fallback: [], cap: cap) == ["wss://a.example"])
    }
}
