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
        var seen = Set<String>()
        func clean(_ urls: [String]) -> [String] {
            PlannerLogic.writeTargets(urls, excluding: Set(RelayDefaults.members))
                .compactMap(RelayUrlValidator.normalize)
                .filter { seen.insert($0).inserted }
        }
        let list = clean(writeRelays)
        own = list.isEmpty ? clean(RelayDefaults.defaults) : list
        extra = clean(RelayDefaults.defaults)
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

/// The socket side of a read, replaceable in tests.
struct PlannerRelayTransport {
    var subscribe: (_ subId: String, _ relays: [String], _ filter: NostrFilter, _ sink: RelaySink) async -> Void
    /// Which of the subscription's relays have an open connection right now.
    var connected: (_ subId: String) async -> Set<String>
    var unsubscribe: (_ subId: String) async -> Void

    static let live = PlannerRelayTransport(
        subscribe: { subId, relays, filter, sink in
            let req = "[\"REQ\",\"\(subId)\",\(filter.toJSON())]"
            await RelayConnectionPool.shared.register(
                subId: subId, relays: relays.compactMap(RelayPool.wsURL).map { (url: $0, req: req) }, sink: sink
            )
        },
        connected: { await RelayConnectionPool.shared.openRelays(subId: $0) },
        unsubscribe: { await RelayConnectionPool.shared.deregister(subId: $0) }
    )
}

/// Reads the cook's meal-plan records for some weeks, following each relay by
/// itself. `RelayPool.query` can't be used: it doesn't say which relay sent what,
/// and ignores refusals.
struct PlannerRelayReader {

    /// From web `ownRecords.ts`.
    enum Timing {
        /// A relay that isn't connected by now has failed.
        static let connect: TimeInterval = 4
        /// A connected relay that sends nothing for this long has failed.
        static let silence: TimeInterval = 10
        /// Once the read is complete, how long the rest get: connected, or not.
        static let slowGrace: TimeInterval = 3
        static let downGrace: TimeInterval = 1
        static let extraGrace: TimeInterval = 1
        static let poll: TimeInterval = 0.05
    }

    var transport: PlannerRelayTransport = .live
    var clock: PlannerClock = .live

    /// `everyRelay` is for the check before a save. It waits for every connected
    /// relay, and names those that went silent: one may hold something the others
    /// don't.
    func read(weeks: [String], author: String, relays: PlannerRelays, everyRelay: Bool) async -> [String: PlannerWeekRead] {
        let inbox = Inbox()
        let subId = "mp-" + String(UUID().uuidString.prefix(8)).lowercased()
        let filter = NostrFilter(
            kinds: [MealPlanEvents.kind], authors: [author], dTags: weeks.map(MealPlanWeek.dTag(for:))
        )
        let sink = RelaySink(
            onEvent: { event, relay in inbox.add(relay, .event(event)) },
            onEose: { relay in inbox.add(relay, .eose) },
            onClosed: { relay, _ in inbox.add(relay, .refused) },
            onAuth: { relay in inbox.add(relay, .login) }
        )
        await transport.subscribe(subId, relays.own + relays.extra, filter, sink)

        let started = clock.now()
        var states: [String: RelayState] = [:]
        for url in relays.own + relays.extra { states[url] = RelayState(lastHeard: started) }
        var newest: [String: NostrEvent] = [:]
        var checked: [String: Bool] = [:]

        func reads(_ week: String) -> [PlannerRelayRead] {
            relays.own.map { url in
                PlannerRelayRead(url: url, done: states[url]?.done == true, found: states[url]?.found.contains(week) == true)
            }
        }

        var graceEnds: TimeInterval?
        var ownEnded: TimeInterval?

        while !Task.isCancelled {
            let open = await transport.connected(subId)
            let now = clock.now()

            for message in inbox.drain() {
                guard var state = states[message.relay] else { continue }
                state.lastHeard = now
                state.connected = true
                switch message.kind {
                case .event(let event):
                    state.wantsLogin = false
                    if let week = MealPlanEvents.weekId(of: event), weeks.contains(week), event.pubkey == author {
                        // The relay pool doesn't check signatures.
                        let valid = checked[event.id + event.sig] ?? event.hasValidSignature()
                        checked[event.id + event.sig] = valid
                        if valid {
                            state.found.insert(week)
                            if PlannerLogic.isNewer(event, than: newest[week]) { newest[week] = event }
                        }
                    }
                case .eose:
                    state.done = true
                    state.wantsLogin = false
                case .refused:
                    state.failed = true
                case .login:
                    state.wantsLogin = true
                }
                states[message.relay] = state
            }

            for (url, var state) in states where state.pending {
                if open.contains(url), !state.connected {
                    state.connected = true
                    state.lastHeard = now
                }
                if !state.connected {
                    state.failed = now - started >= Timing.connect
                } else if now - state.lastHeard >= Timing.silence {
                    state.failed = true
                    // Asked for a login it didn't get: that's a refusal.
                    state.silent = !state.wantsLogin
                }
                states[url] = state
            }

            if ownEnded == nil {
                let pending = relays.own.filter { states[$0]?.pending == true }
                let waiting = pending.contains { states[$0]?.connected == true }
                if pending.isEmpty {
                    ownEnded = now
                } else if let ends = graceEnds {
                    if now >= ends {
                        graceEnds = nil
                        // One may have started sending records, or connected, since.
                        if weeks.allSatisfy({ PlannerRelays.isComplete(reads($0)) }), !(everyRelay && waiting) {
                            ownEnded = now
                        }
                    }
                } else if weeks.allSatisfy({ PlannerRelays.isComplete(reads($0)) }), !(everyRelay && waiting) {
                    graceEnds = now + (waiting ? Timing.slowGrace : Timing.downGrace)
                }
            }
            if let ownEnded, now - ownEnded >= Timing.extraGrace
                || !relays.extra.contains(where: { states[$0]?.pending == true }) { break }

            try? await clock.sleep(Timing.poll)
        }
        await transport.unsubscribe(subId)

        let trusted = !Task.isCancelled
        let unfinished = Set(relays.own.filter { states[$0]?.done != true })
        let silent = unfinished.filter { states[$0]?.silent == true }
        return Dictionary(uniqueKeysWithValues: weeks.map { week in
            let own = reads(week)
            return (week, PlannerWeekRead(
                event: newest[week],
                complete: trusted && PlannerRelays.isComplete(own),
                foundOnOwn: own.contains(where: \.found),
                unfinished: unfinished,
                silent: silent
            ))
        })
    }

    private struct RelayState {
        var lastHeard: TimeInterval
        var connected = false
        var done = false
        var failed = false
        var silent = false
        var wantsLogin = false
        var found: Set<String> = []
        var pending: Bool { !done && !failed }
    }

    /// Collects what relays send, from their own threads.
    private nonisolated final class Inbox: @unchecked Sendable {
        enum Kind { case event(NostrEvent), eose, refused, login }

        private let lock = NSLock()
        private var messages: [(relay: String, kind: Kind)] = []

        func add(_ relay: String, _ kind: Kind) {
            lock.lock(); defer { lock.unlock() }
            messages.append((relay, kind))
        }

        func drain() -> [(relay: String, kind: Kind)] {
            lock.lock(); defer { lock.unlock() }
            defer { messages.removeAll() }
            return messages
        }
    }
}
