import Foundation

/// Sends gift wraps and says who has them. Each wrap can be read by one person only, so
/// one person's relay never stands in for another's.
@MainActor
enum PrivateDelivery {
    struct Copy {
        let recipient: String
        let wrap: NostrEvent
        /// Empty when none are known. That person counts as missed.
        let relays: [String]
    }

    /// The relays that accepted, per person. Whoever isn't in it was missed.
    static func send(_ copies: [Copy], from sender: String) async -> [String: [String]] {
        await withTaskGroup(of: (String, [String]).self) { group in
            for copy in copies where !copy.relays.isEmpty {
                group.addTask {
                    // 8 s leaves room for the login that many inbox relays ask for.
                    (copy.recipient, await RelayPool.publish(
                        event: copy.wrap, to: copy.relays, timeout: 8, account: .sender(sender)
                    ))
                }
            }
            var accepted: [String: [String]] = [:]
            for await (recipient, relays) in group where !relays.isEmpty { accepted[recipient] = relays }
            return accepted
        }
    }

    // MARK: Where to

    struct Addresses {
        fileprivate let lookedUpAt: Int
        /// Per person. Empty when they have no relays for this, and missing when that couldn't be
        /// looked up.
        let relays: [String: [String]]
    }

    static func addresses(of people: [String]) async -> Addresses {
        let now = NostrClock.now()
        return Addresses(lookedUpAt: now, relays: await lookUp(people, checkedSince: nil))
    }

    private static func lookUp(_ people: [String], checkedSince: Int?) async -> [String: [String]] {
        await withTaskGroup(of: (String, [String]?).self) { group in
            for person in people {
                group.addTask { (person, await PeerRelayResolver.resolveWithSource(pubkey: person, checkedSince: checkedSince)?.urls) }
            }
            var found: [String: [String]] = [:]
            for await (person, relays) in group { found[person] = relays }
            return found
        }
    }

    /// `send`, and once more for those it missed, if they moved to other relays: a saved address may
    /// be hours old. They get the same gift wrap there.
    static func deliver(_ wraps: [String: NostrEvent], to addresses: Addresses, from sender: String) async -> [String: [String]] {
        func copies(_ relays: [String: [String]]) -> [Copy] {
            wraps.compactMap { person, wrap in relays[person].map { Copy(recipient: person, wrap: wrap, relays: $0) } }
        }
        let accepted = await send(copies(addresses.relays), from: sender)
        let missed = wraps.keys.filter { accepted[$0] == nil }
        guard !missed.isEmpty else { return accepted }
        var moved = await lookUp(missed, checkedSince: addresses.lookedUpAt)
        for (person, relays) in moved { moved[person] = relays.filter { addresses.relays[person]?.contains($0) != true } }
        return accepted.merging(await send(copies(moved), from: sender)) { first, _ in first }
    }

    // MARK: One at a time

    private static var sending: Set<String> = []

    /// False while the same message is still on its way, for example from before an account switch.
    static func begin(_ rumorId: String, from sender: String) -> Bool { sending.insert("\(sender)|\(rumorId)").inserted }
    static func end(_ rumorId: String, from sender: String) { sending.remove("\(sender)|\(rumorId)") }
    static func isSending(_ rumorId: String, from sender: String) -> Bool { sending.contains("\(sender)|\(rumorId)") }

    // MARK: Everything a member can read about it, in one place

    static let notDelivered = "Not delivered. Tap to try again."

    /// For a group message that some have.
    static func notDelivered(to names: [String]) -> String {
        let who: String
        switch names.count {
        case 0: return notDelivered
        case 1: who = names[0]
        case 2: who = "\(names[0]) and \(names[1])"
        case 3: who = "\(names[0]), \(names[1]) and \(names[2])"
        default: who = "\(names[0]), \(names[1]) and \(names.count - 2) others"
        }
        return "Not delivered to \(who). Tap to try again."
    }

    static let reactionRemoved = "We couldn't confirm that your reaction was delivered, so it was removed."
}
