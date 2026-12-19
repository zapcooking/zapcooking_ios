import Foundation

/// How far one relay has been read, for one week.
nonisolated struct PlannerRelayRead: Equatable {
    let url: String
    /// It sent `EOSE`.
    var done: Bool
    /// It sent at least one valid record for this week.
    var found: Bool
}

/// The relays a planner read or save uses. Never includes pantry.
nonisolated struct PlannerRelays: Equatable {
    /// The cook's write relays, or the defaults when there is no relay list. They
    /// decide whether a read is complete, and they get every save.
    let own: [String]
    /// Asked for a newer version too, but never waited on for long.
    let extra: [String]

    init(own: [String], extra: [String]) {
        self.own = own
        self.extra = extra
    }

    /// `writeRelays` is the cook's own list, empty when there is none.
    init(writeRelays: [String]) {
        let defaults = Self.clean(RelayDefaults.defaults)
        let list = Self.clean(writeRelays)
        let own = list.isEmpty ? defaults : list
        self.init(own: own, extra: defaults.filter { !own.contains($0) })
    }

    /// Usable addresses, each once, without pantry.
    static func clean(_ urls: [String]) -> [String] {
        var seen = Set<String>()
        return PlannerLogic.writeTargets(urls, excluding: Set(RelayDefaults.members))
            .compactMap(RelayUrlValidator.normalize)
            .filter { seen.insert($0).inserted }
    }

    /// These refuse kind 30078, so having none proves nothing. nostr.wine takes it
    /// from paying members. Same list as web's `NON_LIST_RELAYS`.
    private static let refusing: Set<String> = ["wss://purplepag.es", "wss://nostr.wine"]
    /// Default relays known to store it.
    private static let storing: Set<String> = ["wss://nos.lol", "wss://relay.primal.net"]

    /// Can these reads be trusted to have found the newest version? Port of web
    /// `ownRecords.ts` `isComplete`.
    ///
    /// - Something was found: a relay that has none evidently doesn't store it, so
    ///   it doesn't count. Half of the rest must have finished.
    /// - Nothing was found: more than half must say so, or exactly half when one
    ///   of them is a default relay known to store these records.
    static func isComplete(_ reads: [PlannerRelayRead]) -> Bool {
        func key(_ read: PlannerRelayRead) -> String { RelayUrlValidator.normalize(read.url) ?? read.url }
        let mayStore = reads.filter { $0.found || !refusing.contains(key($0)) }
        if mayStore.contains(where: \.found) {
            let counted = mayStore.filter { $0.found || !$0.done }
            let done = counted.filter(\.done).count
            return done > 0 && done * 2 >= counted.count
        }
        let counted = mayStore.isEmpty ? reads : mayStore
        let done = counted.filter(\.done)
        if done.count * 2 > counted.count { return true }
        return done.count * 2 == counted.count && done.contains { storing.contains(key($0)) }
    }
}

/// What a read found for one week.
nonisolated struct PlannerWeekRead {
    /// The newest valid record any relay sent.
    var event: NostrEvent?
    /// `isComplete` over the cook's own relays.
    var complete: Bool
    /// One of the cook's own relays sent a record.
    var foundOnOwn: Bool
    /// The cook's own relays that didn't finish.
    var unfinished: Set<String>
    /// Those that are connected, but sent nothing for `Timing.silence`.
    var silent: Set<String> = []

    /// Can `newest` be trusted as the newest version? It may come from this read,
    /// the device or an extra relay. If none of the cook's own relays has the week,
    /// only a read that all of them finished is enough, apart from those in `skipping`.
    func confirms(_ newest: NostrEvent?, skipping: Set<String> = []) -> Bool {
        complete && (newest == nil || foundOnOwn || unfinished.isSubset(of: skipping))
    }
}

/// Relays that connect but never answer. One may hold a newer version, so a save
/// stops for it. If it's still silent when the cook taps Try again, saves go on
/// without it until the app restarts: otherwise a dead relay would stop them for
/// good. Same rule as web's `silentRelays.ts`.
@MainActor
final class PlannerSilentRelays {
    /// Saves don't stop for these any more.
    private var skipped: Set<String> = []
    /// What the last save of each week stopped for.
    private var stoppedFor: [String: Set<String>] = [:]

    private static var accounts: [String: PlannerSilentRelays] = [:]

    /// One per account, kept until the app restarts. Another account on this device
    /// makes its own choice.
    static func of(_ pubkey: String) -> PlannerSilentRelays {
        if let known = accounts[pubkey] { return known }
        let new = PlannerSilentRelays()
        accounts[pubkey] = new
        return new
    }

    /// Call after the read before a save. False when the save has to stop.
    /// `enough`: the relays that did answer confirm the newest version.
    /// `tapped`: the cook tapped Try again for this save.
    func goOn(_ week: String, enough: Bool, silent: Set<String>, tapped: Bool) -> Bool {
        let new = enough ? silent.subtracting(skipped) : []
        let accepted = new.isEmpty || (tapped && new.isSubset(of: stoppedFor[week] ?? []))
        guard enough, accepted else {
            stoppedFor[week] = new
            return false
        }
        skipped.formUnion(new)
        stoppedFor[week] = nil
        return true
    }
}

/// Time, replaceable in tests.
struct PlannerClock {
    /// Seconds that only go up.
    var now: () -> TimeInterval
    var sleep: (TimeInterval) async throws -> Void

    static let live = PlannerClock(
        now: { ProcessInfo.processInfo.systemUptime },
        sleep: { try await Task.sleep(for: .seconds($0)) }
    )
}

/// The socket side of a read, replaceable in tests. The planner only needs one
/// filter per request.
struct PlannerRelayTransport {
    var subscribe: (_ subId: String, _ relays: [String], _ filter: NostrFilter, _ sink: RelaySink) async -> Void
    /// Which of the subscription's relays have an open connection right now.
    var connected: (_ subId: String) async -> Set<String>
    var unsubscribe: (_ subId: String) async -> Void

    static let live = PlannerRelayTransport(
        subscribe: { await RelayReadTransport.live.subscribe($0, $1, [$2], $3) },
        connected: RelayReadTransport.live.connected,
        unsubscribe: RelayReadTransport.live.unsubscribe
    )
}

/// Reads the cook's meal-plan records for some weeks with `RelayReader`.
struct PlannerRelayReader {

    var transport: PlannerRelayTransport = .live
    var clock: PlannerClock = .live

    /// `everyRelay` is for the check before a save. It waits for every connected
    /// relay, and names those that went silent: one may hold something the others
    /// don't.
    func read(weeks: [String], author: String, relays: PlannerRelays, everyRelay: Bool) async -> [String: PlannerWeekRead] {
        let transport = transport
        let reader = RelayReader(
            transport: RelayReadTransport(
                subscribe: { subId, relays, filters, sink in
                    for filter in filters { await transport.subscribe(subId, relays, filter, sink) }
                },
                connected: transport.connected,
                unsubscribe: transport.unsubscribe
            ),
            clock: clock
        )
        let filter = NostrFilter(
            kinds: [MealPlanEvents.kind], authors: [author], dTags: weeks.map(MealPlanWeek.dTag(for:))
        )
        let reads = await reader.read(
            weeks, prefix: "mp", filters: [filter], relays: relays, everyRelay: everyRelay,
            item: { $0.pubkey == author ? MealPlanEvents.weekId(of: $0) : nil }
        )
        return reads.mapValues { read in
            PlannerWeekRead(
                event: read.events.reduce(nil) { PlannerLogic.isNewer($1, than: $0) ? $1 : $0 },
                complete: read.complete, foundOnOwn: read.foundOnOwn,
                unfinished: read.unfinished, silent: read.silent
            )
        }
    }
}
