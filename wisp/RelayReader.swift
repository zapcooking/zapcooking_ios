import Foundation

/// The socket side of a read, replaceable in tests.
struct RelayReadTransport {
    /// All of `filters` go to each relay in one request.
    var subscribe: (_ subId: String, _ relays: [String], _ filters: [NostrFilter], _ sink: RelaySink) async -> Void
    /// Which of the subscription's relays have an open connection right now.
    var connected: (_ subId: String) async -> Set<String>
    var unsubscribe: (_ subId: String) async -> Void

    static let live = RelayReadTransport(
        subscribe: { subId, relays, filters, sink in
            let req = "[\"REQ\",\"\(subId)\",\(filters.map { $0.toJSON() }.joined(separator: ","))]"
            await RelayConnectionPool.shared.register(
                subId: subId, relays: relays.compactMap(RelayPool.wsURL).map { (url: $0, req: req) },
                account: RelayLogins.shared.requestAccount, sink: sink,
                // Used for a person's own records. They'd see an error while the relay is
                // back already.
                reconnectNow: true
            )
        },
        connected: { await RelayConnectionPool.shared.openRelays(subId: $0) },
        unsubscribe: { await RelayConnectionPool.shared.deregister(subId: $0) }
    )
}

/// What a read found for one thing that was asked for.
nonisolated struct RelayItemRead {
    /// Every different event with a valid signature, from any relay.
    var events: [NostrEvent] = []
    /// A relay sent an event for this that isn't genuine, or one nobody asked for. Finding
    /// nothing is no proof then that there is nothing.
    var sentBad = false
    /// `PlannerRelays.isComplete` over the deciding relays.
    var complete = false
    /// One of the deciding relays sent an event.
    var foundOnOwn = false
    /// The deciding relays that finished.
    var finished: Set<String> = []
    /// The deciding relays that didn't.
    var unfinished: Set<String> = []
    /// Those that are connected, but sent nothing for `Timing.silence`.
    var silent: Set<String> = []
}

/// Reads some events, following each relay by itself. `RelayPool.query` can't be
/// used where "nothing" has to be told apart from "no answer": it doesn't say which
/// relay sent what, and ignores refusals.
struct RelayReader {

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

    /// A relay that sent this many events that aren't genuine has failed.
    static let badEvents = 50

    var transport: RelayReadTransport = .live
    var clock: PlannerClock = .live

    /// - `items`: the things asked for. Each one gets its own answer.
    /// - `item`: which of them an event belongs to. Nil for an event nobody asked for.
    /// - `relays`: `own` decide whether the read is complete.
    /// - `everyRelay`: waits for every connected relay, also after the read is complete.
    /// - `needed`: a deciding relay that also has to finish, or fail, before the read
    ///   ends without an answer. `isAnswer` says whether an item's events are one.
    /// - `limit`: the longest it may take.
    /// - `onEvent`: each new event, as it arrives.
    /// - `onFinished`: each deciding relay that finished, after its events. The read may
    ///   still go on for the others.
    func read<Item: Hashable>(
        _ items: [Item], prefix: String, filters: [NostrFilter], relays: PlannerRelays,
        everyRelay: Bool = false, needed: String? = nil, limit: TimeInterval = .infinity,
        item: (NostrEvent) -> Item?,
        isAnswer: (Item, [NostrEvent]) -> Bool = { !$1.isEmpty },
        onEvent: (Item, NostrEvent) -> Void = { _, _ in },
        onFinished: (_ relay: String) -> Void = { _ in }
    ) async -> [Item: RelayItemRead] {
        let inbox = Inbox()
        let subId = prefix + "-" + String(UUID().uuidString.prefix(8)).lowercased()
        let sink = RelaySink(
            onEvent: { event, relay in inbox.add(relay, .event(event)) },
            onEose: { relay in inbox.add(relay, .eose) },
            onClosed: { relay, _ in inbox.add(relay, .refused) },
            onAuth: { relay in inbox.add(relay, .login) }
        )
        await transport.subscribe(subId, relays.own + relays.extra, filters, sink)

        let asked = Set(items)
        let started = clock.now()
        var states: [String: RelayState<Item>] = [:]
        for url in relays.own + relays.extra { states[url] = RelayState(lastHeard: started) }
        var events: [Item: [NostrEvent]] = [:]
        /// By `fingerprint`, which covers every field.
        var checked: [Int: Bool] = [:]
        var bad: Set<Item> = []
        var sentOther = false

        func reads(_ item: Item) -> [PlannerRelayRead] {
            relays.own.map { url in
                PlannerRelayRead(url: url, done: states[url]?.done == true, found: states[url]?.found.contains(item) == true)
            }
        }
        func isSettled() -> Bool {
            guard items.allSatisfy({ PlannerRelays.isComplete(reads($0)) }) else { return false }
            guard let needed, states[needed]?.pending == true else { return true }
            return items.allSatisfy { isAnswer($0, events[$0] ?? []) }
        }

        var graceEnds: TimeInterval?
        var ownEnded: TimeInterval?

        while !Task.isCancelled {
            let open = await transport.connected(subId)
            let now = clock.now()

            for message in inbox.drain() {
                guard var state = states[message.relay], state.bad < Self.badEvents else { continue }
                state.lastHeard = now
                state.connected = true
                switch message.kind {
                case .event(let event):
                    state.wantsLogin = false
                    if let item = item(event), asked.contains(item) {
                        // The relay pool doesn't check signatures.
                        let key = event.fingerprint
                        let isNew = checked[key] == nil
                        let valid = checked[key] ?? event.hasValidSignature()
                        checked[key] = valid
                        if valid {
                            state.found.insert(item)
                            if isNew, events[item]?.contains(where: { $0.id == event.id }) != true {
                                events[item, default: []].append(event)
                                onEvent(item, event)
                            }
                        } else {
                            bad.insert(item)
                            state.bad += 1
                            state.failed = state.failed || state.bad == Self.badEvents
                        }
                    } else {
                        sentOther = true
                    }
                case .eose:
                    if !state.done, relays.own.contains(message.relay) { onFinished(message.relay) }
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
                        // One may have started sending events, or connected, since.
                        if isSettled(), !(everyRelay && waiting) { ownEnded = now }
                    }
                } else if isSettled(), !(everyRelay && waiting) {
                    graceEnds = now + (waiting ? Timing.slowGrace : Timing.downGrace)
                }
            }
            if let ownEnded, now - ownEnded >= Timing.extraGrace
                || !relays.extra.contains(where: { states[$0]?.pending == true }) { break }
            if now - started >= limit { break }

            try? await clock.sleep(Timing.poll)
        }
        await transport.unsubscribe(subId)

        let trusted = !Task.isCancelled
        let finished = Set(relays.own.filter { states[$0]?.done == true })
        let unfinished = Set(relays.own).subtracting(finished)
        let silent = unfinished.filter { states[$0]?.silent == true }
        var result: [Item: RelayItemRead] = [:]
        for item in items {
            let own = reads(item)
            result[item] = RelayItemRead(
                events: events[item] ?? [],
                sentBad: sentOther || bad.contains(item),
                complete: trusted && PlannerRelays.isComplete(own),
                foundOnOwn: own.contains(where: \.found),
                finished: trusted ? finished : [],
                unfinished: unfinished,
                silent: silent
            )
        }
        return result
    }

    private struct RelayState<Item: Hashable> {
        var lastHeard: TimeInterval
        var connected = false
        var done = false
        var failed = false
        var silent = false
        var wantsLogin = false
        var bad = 0
        var found: Set<Item> = []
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
