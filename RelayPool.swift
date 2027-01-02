import Foundation
import os

/// A relay-side NIP-42 challenge that the user hasn't pre-approved. Surfaced via
/// `RelayPool.pendingAuth` so the UI can prompt for approval. Once approved, the
/// caller flips the relay's `auth` flag in `RelaySettingsRepository`; subsequent
/// connects will auto-sign through `RelayLogins`.
struct PendingAuthRequest: Sendable, Identifiable {
    let relayUrl: String
    let challenge: String
    var id: String { relayUrl }
}

/// Public facade over the relay layer. Connection management lives in
/// `RelayConnectionPool` — one persistent, multiplexed WebSocket per relay,
/// reused across every `query`/`stream`/`subscribe` (these previously each
/// opened a brand-new `URLSession` + socket per relay per call, which during
/// scroll exhausted the OS network-flow budget and was the dominant cause of
/// jank). The public API here is unchanged so callers don't move.
enum RelayPool {

    /// `URLSession.webSocketTask(with:)` throws an uncatchable Objective-C exception when
    /// given a URL whose scheme isn't `ws`/`wss`. `URL(string:)` happily parses something
    /// like `"relay.example.com"` into a non-nil URL with no scheme, so we have to filter
    /// them out ourselves before handing them to URLSession.
    nonisolated static func wsURL(_ raw: String) -> URL? {
        guard let url = URL(string: raw),
              let scheme = url.scheme?.lowercased(),
              scheme == "ws" || scheme == "wss"
        else { return nil }
        return url
    }

    // MARK: - NIP-42

    private static let _pendingAuth = AsyncStream<PendingAuthRequest>.makeStream(bufferingPolicy: .bufferingNewest(8))

    /// Stream of NIP-42 challenges from relays that are not pre-approved. The
    /// MainView task drains this and presents `RelayAuthApprovalSheet`.
    static var pendingAuth: AsyncStream<PendingAuthRequest> { _pendingAuth.stream }

    private static func emitPendingAuth(url: String, challenge: String) {
        // No-op: AUTH is handled silently via `RelayLogins` whenever a keypair is available.
    }

    /// Sign and send an AUTH response as `account`, the one that started the request.
    /// Returns the auth event's id when the AUTH was sent, or nil when it wasn't
    /// (`RelayLogins.answer`). The connection stays up, and subs that need a login just
    /// return nothing. Callers decide on retries.
    static func respondToAuthChallenge(challenge: String, urlString: String, ws: URLSessionWebSocketTask,
                                       account: String?, logins: RelayLogins = .shared) async -> String? {
        relayPoolLog.notice("AUTH challenge from \(urlString, privacy: .public)")
        guard let event = await logins.answer(challenge: challenge, relayUrl: urlString, account: account) else { return nil }
        do {
            try await ws.send(.string("[\"AUTH\",\(event.toJSON())]"))
            return event.id
        } catch {
            return nil
        }
    }

    // MARK: - One-shot query (collect until EOSE / timeout)

    static func query(
        relays: [String],
        filter: NostrFilter,
        timeout: TimeInterval = 8,
        waitForAllRelays: Bool = false,
        reconnectNow: Bool = false
    ) async -> [NostrEvent] {
        await queryReportingAuth(
            relays: relays, filter: filter, timeout: timeout, waitForAllRelays: waitForAllRelays, reconnectNow: reconnectNow
        ).events
    }

    /// Like `query`, but also reports how many distinct relays sent EOSE — i.e. actually
    /// answered the REQ. Lets a caller distinguish "queried successfully, no such event"
    /// (`relaysResponded > 0`) from "couldn't reach anyone" (`== 0`), which matters before
    /// taking a destructive action on an apparent absence — e.g. auto-creating a replaceable
    /// list (kind 10050), where a fresh `createdAt` would clobber a list we merely failed to fetch.
    ///
    /// A relay can send EOSE twice, for example after a login. `eachRelayOnce` counts it once,
    /// for callers that need to know how many relays answered, not just whether any did.
    static func queryDetailed(
        relays: [String],
        filter: NostrFilter,
        timeout: TimeInterval = 8,
        waitForAllRelays: Bool = false,
        eachRelayOnce: Bool = false
    ) async -> (events: [NostrEvent], relaysResponded: Int) {
        let r = await queryReportingAuth(
            relays: relays, filter: filter, timeout: timeout, waitForAllRelays: waitForAllRelays,
            eachRelayOnce: eachRelayOnce
        )
        return (r.events, r.relaysResponded)
    }

    /// Same sockets and AUTH-replay as `query`, plus whether any relay sent
    /// `AUTH` or `CLOSED … auth-required` during the collect. Nourish uses
    /// this so an unexpected challenge on a pinned public REQ is an error,
    /// not an empty corpus.
    ///
    /// `reconnectNow`: see `RelayConnectionPool.register`.
    static func queryReportingAuth(
        relays: [String],
        filter: NostrFilter,
        timeout: TimeInterval = 8,
        waitForAllRelays: Bool = false,
        eachRelayOnce: Bool = false,
        reconnectNow: Bool = false
    ) async -> RelayQueryOutcome {
        let urls = relays.compactMap(Self.wsURL)
        guard !urls.isEmpty, let filter = filter.withoutPrivatePosts() else {
            return RelayQueryOutcome(events: [], relaysResponded: 0, authChallenged: false)
        }

        let subId = "q-" + String(UUID().uuidString.prefix(8)).lowercased()
        let reqFrame = "[\"REQ\",\"\(subId)\",\(filter.toJSON())]"
        let relayReqs = urls.map { (url: $0, req: reqFrame) }
        let total = Set(urls.map(\.absoluteString)).count

        let collector = QueryCollector(eachRelayOnce: eachRelayOnce)
        let sink = RelaySink(
            onEvent: { event, relay in collector.add(event, from: relay) },
            onEose: { relay in collector.markEose(relay) },
            onAuth: { _ in collector.markAuth() },
            onBlocked: { id, createdAt in collector.addBlocked(id, createdAt) }
        )
        await RelayConnectionPool.shared.register(
            subId: subId, relays: relayReqs, account: RelayLogins.shared.requestAccount, sink: sink,
            reconnectNow: reconnectNow
        )

        // Same cutoff semantics as before: fast path breaks shortly after the
        // first relay's EOSE; `waitForAllRelays` waits for every relay or the
        // deadline (rare-event lookups that may live on a single relay).
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if waitForAllRelays {
                if collector.eoseCount >= total { break }
            } else {
                if collector.eoseCount > 0 { break }
            }
            try? await Task.sleep(for: .milliseconds(50))
        }
        if !waitForAllRelays, collector.eoseCount > 0 {
            try? await Task.sleep(for: .seconds(1.5))  // straggler grace
        }

        await RelayConnectionPool.shared.deregister(subId: subId)
        return RelayQueryOutcome(
            events: collector.events,
            relaysResponded: collector.eoseCount,
            authChallenged: collector.authChallenged,
            blocked: collector.blocked
        )
    }

    // MARK: - Streaming query (one-shot, per-relay filters)

    /// Streaming `query`: yields events as they arrive across all relays, dedup'd
    /// by id. Finishes when every relay has EOSE'd or the global `timeout` fires.
    static func stream(
        queries: [RelayQuery],
        timeout: TimeInterval = 15
    ) -> AsyncStream<(event: NostrEvent, relayUrl: String)> {
        let account = RelayLogins.shared.requestAccount
        return AsyncStream { continuation in
            let subId = "s-" + String(UUID().uuidString.prefix(8)).lowercased()
            var relayReqs: [(url: URL, req: String)] = []
            for q in queries {
                let filters = q.filters.compactMap { $0.withoutPrivatePosts() }
                guard !filters.isEmpty, let url = Self.wsURL(q.relayUrl) else { continue }
                let joined = filters.map { $0.toJSON() }.joined(separator: ",")
                relayReqs.append((url, "[\"REQ\",\"\(subId)\",\(joined)]"))
            }
            guard !relayReqs.isEmpty else { continuation.finish(); return }
            let total = Set(relayReqs.map { $0.url.absoluteString }).count

            let dedupe = SyncDedupe()
            let eose = Counter()
            let sink = RelaySink(
                onEvent: { event, relay in
                    if dedupe.insert(event, from: relay) { continuation.yield((event, relay)) }
                },
                onEose: { _ in
                    if eose.increment() >= total { continuation.finish() }
                }
            )

            Task { await RelayConnectionPool.shared.register(subId: subId, relays: relayReqs, account: account, sink: sink) }

            let timeoutTask = Task {
                try? await Task.sleep(for: .seconds(timeout))
                continuation.finish()
            }
            continuation.onTermination = { _ in
                timeoutTask.cancel()
                Task { await RelayConnectionPool.shared.deregister(subId: subId) }
            }
        }
    }

    // MARK: - Live subscriptions (persistent)

    /// Open a persistent multi-relay subscription. Stays open after EOSE for live
    /// delivery; the connection pool re-issues the REQ automatically on reconnect
    /// and after NIP-42 AUTH. Cancel via `RelaySubscription.cancel()`.
    static func subscribe(relays: [String], filter: NostrFilter, id: String,
                          bypassConnectionCap: Bool = false,
                          dedupeBeforeYield: Bool = true,
                          pool: RelayConnectionPool = .shared) -> RelaySubscription {
        subscribe(relays: relays, filters: [filter], id: id,
                  bypassConnectionCap: bypassConnectionCap,
                  dedupeBeforeYield: dedupeBeforeYield, pool: pool)
    }

    /// Multi-filter variant: one REQ per relay carrying every filter, which
    /// relays treat as OR. The thread view needs this to pair a `#e` reply
    /// filter (NIP-10's whole tree) with a `#E` comment filter (NIP-22's root
    /// scope) — combining both tag filters into one filter would AND them and
    /// match nothing but top-level comments.
    static func subscribe(relays: [String], filters: [NostrFilter], id: String,
                          bypassConnectionCap: Bool = false,
                          dedupeBeforeYield: Bool = true,
                          pool: RelayConnectionPool = .shared) -> RelaySubscription {
        let sub = RelaySubscription(id: id, dedupeBeforeYield: dedupeBeforeYield, pool: pool)
        let filters = filters.compactMap { $0.withoutPrivatePosts() }
        guard !filters.isEmpty else { return sub }
        let joined = filters.map { $0.toJSON() }.joined(separator: ",")
        let reqFrame = "[\"REQ\",\"\(id)\",\(joined)]"
        sub.setREQ(reqFrame)
        let relayReqs = relays.compactMap(Self.wsURL).map { (url: $0, req: reqFrame) }
        let sink = RelaySink(onEvent: { [weak sub] event, relay in
            sub?.deliver(event: event, relayUrl: relay)
        })
        let account = pool.logins.requestAccount
        Task { await pool.register(subId: id, relays: relayReqs, account: account, sink: sink,
                                   bypassConnectionCap: bypassConnectionCap) }
        return sub
    }

    /// Persistent outbox-routed subscription: one multi-filter REQ per relay (so a
    /// relay with >200 routed authors gets one connection and one REQ). The home
    /// feed uses this.
    ///
    /// `observer` hears this subscription's deliveries and backlog ends
    /// (`RelayBacklogObserver`). The Follows feed uses it to know when a
    /// load has settled (#188).
    static func subscribe(queries: [RelayQuery], id: String,
                          observer: RelayBacklogObserver? = nil) -> RelaySubscription {
        let sub = RelaySubscription(id: id)
        var relayReqs: [(url: URL, req: String)] = []
        for query in queries {
            let filters = query.filters.compactMap { $0.withoutPrivatePosts() }
            guard !filters.isEmpty, let url = Self.wsURL(query.relayUrl) else { continue }
            let joined = filters.map { $0.toJSON() }.joined(separator: ",")
            relayReqs.append((url, "[\"REQ\",\"\(id)\",\(joined)]"))
        }
        let sink = RelaySink(
            onEvent: { [weak sub] event, relay in
                observer?.delivered(event, from: relay)
                sub?.deliver(event: event, relayUrl: relay)
            },
            onEose: { [weak sub] relay in
                observer?.answered(relayUrl: relay, streamCount: sub?.yieldedCount ?? 0)
            },
            onClosed: { [weak sub] relay, reason in
                observer?.rejected(relayUrl: relay, reason: reason, streamCount: sub?.yieldedCount ?? 0)
            }
        )
        let account = RelayLogins.shared.requestAccount
        Task { await RelayConnectionPool.shared.register(subId: id, relays: relayReqs, account: account, sink: sink) }
        return sub
    }

    // MARK: - Publish

    #if DEBUG
    /// Set by tests: sees what would be sent, and answers for the relays that accepted it.
    /// Nil sends it as usual, so a test only answers for its own made-up relays.
    static var publishProbe: ((NostrEvent, [String]) -> [String]?)?
    #endif

    /// Shared session for one-shot publishes. Publishing is low-volume and
    /// user-initiated (post / reaction / zap), so it stays a short-lived
    /// request-reply rather than going through the persistent pool — but it no
    /// longer spins up a fresh `URLSession` per relay per publish.
    private static let publishSession: URLSession = {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 10
        return URLSession(configuration: cfg)
    }()

    /// One-shot publish: send an EVENT to each relay, await server reply (OK / NOTICE) or timeout.
    /// Returns the set of relay URLs that responded with OK.
    /// A hard timeout cancels the socket — `ws.receive()` can otherwise block past the deadline
    /// on relays that accept the connection but never send `OK` (some implementations drop OKs).
    /// `onAccept` fires per accepting relay before the URL is returned through the group, so
    /// `PostPublisher` can tick its `Broadcasting n/N` pill counter in real time.
    /// `onRefuse` gets the reason, in lower case, of each relay that said no.
    /// `account` is who may log in if a relay asks for it. Name the sender when the event
    /// is signed with another key.
    @discardableResult
    static func publish(
        event: NostrEvent,
        to relays: [String],
        timeout: TimeInterval = 4,
        account: RelayPublishAccount = .author,
        logins: RelayLogins = .shared,
        onAccept: (@Sendable (String) -> Void)? = nil,
        onRefuse: (@Sendable (_ why: String) -> Void)? = nil
    ) async -> [String] {
        // Only a private reply has no signature, and that isn't sent as a post.
        guard !event.sig.isEmpty else { return [] }
        #if DEBUG
        if let accepted = publishProbe?(event, relays) { return accepted }
        #endif
        let urls = relays.compactMap(Self.wsURL)
        guard !urls.isEmpty else { return [] }
        let payload = "[\"EVENT\",\(event.toJSON())]"
        let loginAccount: String? = switch account {
        case .author: event.pubkey
        case .sender(let pubkey): pubkey
        case .nobody: nil
        }

        return await withTaskGroup(of: String?.self) { group in
            for url in urls {
                group.addTask {
                    let ws = Self.publishSession.webSocketTask(with: url)
                    ws.resume()
                    let killer = Task {
                        try? await Task.sleep(for: .seconds(timeout))
                        ws.cancel(with: .normalClosure, reason: nil)
                    }
                    defer {
                        killer.cancel()
                        ws.cancel(with: .normalClosure, reason: nil)
                    }
                    do { try await ws.send(.string(payload)) } catch { return nil }
                    var lastChallenge: String?
                    var didResendAfterAuth = false
                    let urlString = url.absoluteString
                    while !Task.isCancelled {
                        do {
                            let msg = try await ws.receive()
                            if case .string(let text) = msg,
                               let data = text.data(using: .utf8),
                               let arr = try? JSONSerialization.jsonObject(with: data) as? [Any],
                               let type = arr.first as? String {
                                if type == "OK", arr.count >= 3,
                                   let eventId = arr[1] as? String,
                                   eventId == event.id,
                                   let ok = arr[2] as? Bool {
                                    if ok {
                                        onAccept?(urlString)
                                        return urlString
                                    }
                                    let reason = (arr.count >= 4 ? (arr[3] as? String ?? "") : "").lowercased()
                                    if reason.hasPrefix("auth-required"), let challenge = lastChallenge {
                                        emitPendingAuth(url: urlString, challenge: challenge)
                                    }
                                    onRefuse?(reason)
                                    return nil
                                } else if type == "AUTH", arr.count >= 2, let challenge = arr[1] as? String {
                                    lastChallenge = challenge
                                    let authEventId = await respondToAuthChallenge(
                                        challenge: challenge, urlString: urlString, ws: ws, account: loginAccount, logins: logins
                                    )
                                    // AUTH-required relays drop the pre-auth EVENT. Replay once.
                                    if authEventId != nil, !didResendAfterAuth {
                                        didResendAfterAuth = true
                                        try? await ws.send(.string(payload))
                                    }
                                }
                            }
                        } catch { return nil }
                    }
                    return nil
                }
            }
            var ok: [String] = []
            for await r in group { if let r { ok.append(r) } }
            return ok
        }
    }
}

// MARK: - RelayQuery

/// `RelayPool.query`, replaceable in tests.
typealias AskRelays = @MainActor @Sendable (
    _ relays: [String], _ filter: NostrFilter, _ timeout: TimeInterval
) async -> [NostrEvent]

/// Outcome of `RelayPool.queryReportingAuth`.
nonisolated struct RelayQueryOutcome: Sendable {
    var events: [NostrEvent]
    var relaysResponded: Int
    var authChallenged: Bool
    /// Dates by id of events the relays sent that the app blocks. A caller that counts a
    /// page needs them: the relays counted them.
    var blocked: [String: Int] = [:]
}

/// One (relay, filters) pair for `RelayPool.stream` / `subscribe(queries:)`.
/// Multiple filters are sent as a single multi-filter `REQ` to that relay —
/// matching Android's `OutboxRouter` and avoiding multiple sockets to one host
/// when an author chunk exceeds the limit.
struct RelayQuery: Sendable {
    let relayUrl: String
    let filters: [NostrFilter]

    init(relayUrl: String, filters: [NostrFilter]) {
        self.relayUrl = relayUrl
        self.filters = filters
    }

    /// Convenience for the common single-filter case.
    init(relayUrl: String, filter: NostrFilter) {
        self.relayUrl = relayUrl
        self.filters = [filter]
    }
}

/// Hears one persistent subscription from the relays' receive loops: off the
/// main actor, synchronously, and in wire order per relay, so every event a
/// relay sent before its `EOSE` is reported before that relay's `answered`.
nonisolated protocol RelayBacklogObserver: Sendable {
    /// Every event a relay sent for the subscription, duplicates included.
    func delivered(_ event: NostrEvent, from relayUrl: String)
    /// The relay ended the backlog with `EOSE`. May repeat (a reconnect
    /// re-issues the REQ). A relay that never connects never answers.
    /// `streamCount` is how many elements the subscription's `events` stream
    /// had yielded at that moment (`RelaySubscription.yieldedCount`): every
    /// event this relay sent before its `EOSE` is among them.
    func answered(relayUrl: String, streamCount: Int)
    /// The relay refused or ended the request with a `CLOSED` other than
    /// `auth-required:` (that one is retried after AUTH and never reaches
    /// here). `reason` is the relay's message, machine-readable prefix
    /// included. The pool does not re-issue a closed REQ.
    func rejected(relayUrl: String, reason: String, streamCount: Int)
}

// MARK: - RelaySubscription

/// A long-lived multi-relay subscription. Events from any relay are deduplicated
/// by id (`EventCopies`) and yielded to `events`. The underlying sockets are owned by
/// `RelayConnectionPool`; cancelling sends `CLOSE` to each relay and detaches
/// this subscription's sink.
final class RelaySubscription: @unchecked Sendable {
    let id: String
    let events: AsyncStream<(event: NostrEvent, relayUrl: String)>
    private let continuation: AsyncStream<(event: NostrEvent, relayUrl: String)>.Continuation
    private let lock = NSLock()
    private var copies = EventCopies()
    private var reqText = ""
    private var cancelled = false
    private var yielded = 0
    /// When false, every copy is yielded, so a consumer that
    /// skips an event (DmGiftWrapIngestor budget/cooldown) sees it again on
    /// the next REQ; its own seen/refused sets own the retry decision.
    private let dedupeBeforeYield: Bool

    private let pool: RelayConnectionPool

    init(id: String, dedupeBeforeYield: Bool = true, pool: RelayConnectionPool = .shared) {
        self.pool = pool
        self.dedupeBeforeYield = dedupeBeforeYield
        self.id = id
        var cont: AsyncStream<(event: NostrEvent, relayUrl: String)>.Continuation!
        self.events = AsyncStream { c in cont = c }
        self.continuation = cont
    }

    /// Stash the REQ frame (only the simple `subscribe(relays:filter:id:)` path
    /// uses it for symmetry; the pool re-issues REQs on reconnect on its own).
    func setREQ(_ text: String) {
        lock.lock(); defer { lock.unlock() }
        reqText = text
    }

    /// Deliver an incoming event, deduplicated across relays. Synchronous so the
    /// pool's receive loop can call it directly without spawning a task per event.
    func deliver(event: NostrEvent, relayUrl: String) {
        lock.lock()
        guard !cancelled, !dedupeBeforeYield || copies.add(event, from: relayUrl) != .drop else {
            lock.unlock()
            return
        }
        // Count and yield under the lock, so `yieldedCount` is always exactly
        // the number of elements ahead of the next one on `events`, whichever
        // relay's receive loop gets here first. `yield` only enqueues.
        yielded += 1
        continuation.yield((event, relayUrl))
        lock.unlock()
    }

    /// How many elements `events` has yielded so far.
    var yieldedCount: Int {
        lock.lock(); defer { lock.unlock() }
        return yielded
    }

    /// Re-broadcast the REQ on every live socket — defeats silent server-side
    /// subscription drops the WebSocket itself doesn't surface as an error.
    func resendREQ() async {
        await pool.resend(subId: id)
    }

    func cancel() {
        lock.lock()
        if cancelled { lock.unlock(); return }
        cancelled = true
        lock.unlock()
        continuation.finish()
        Task { await pool.deregister(subId: id) }
    }
}

// MARK: - Sync collectors (called directly from the pool's receive loop)

/// Lock-protected event collector for one-shot `query`. Keeps one copy of each id.
final class QueryCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var _events: [NostrEvent] = []
    private var copies = EventCopies()
    private var _blocked: [String: Int] = [:]
    private var _eose = 0
    private var _auth = false
    private let eachRelayOnce: Bool
    private var finished = Set<String>()

    init(eachRelayOnce: Bool) { self.eachRelayOnce = eachRelayOnce }

    func add(_ event: NostrEvent, from relay: String) {
        lock.lock(); defer { lock.unlock() }
        switch copies.add(event, from: relay) {
        case .first: _events.append(event)
        case .genuine:
            if let first = _events.firstIndex(where: { $0.id == event.id }) { _events[first] = event }
        case .drop: break
        }
    }
    func addBlocked(_ id: String, _ createdAt: Int) {
        lock.lock(); defer { lock.unlock() }
        _blocked[id] = createdAt
    }
    var blocked: [String: Int] {
        lock.lock(); defer { lock.unlock() }
        return _blocked
    }
    func markEose(_ relay: String) {
        lock.lock(); defer { lock.unlock() }
        if finished.insert(relay).inserted || !eachRelayOnce { _eose += 1 }
    }
    func markAuth() {
        lock.lock(); defer { lock.unlock() }
        _auth = true
    }
    var events: [NostrEvent] {
        lock.lock(); defer { lock.unlock() }
        return _events
    }
    var eoseCount: Int {
        lock.lock(); defer { lock.unlock() }
        return _eose
    }
    var authChallenged: Bool {
        lock.lock(); defer { lock.unlock() }
        return _auth
    }
}

/// Lock-protected `EventCopies` for `stream`.
final class SyncDedupe: @unchecked Sendable {
    private let lock = NSLock()
    private var copies = EventCopies()
    func insert(_ event: NostrEvent, from relay: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return copies.add(event, from: relay) != .drop
    }
}

/// Lock-protected EOSE counter for `stream`.
private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    func increment() -> Int {
        lock.lock(); defer { lock.unlock() }
        n += 1
        return n
    }
}

// MARK: - Connection pool (merged here so the wisp target's explicit
//          root-file membership picks it up without a project-file edit)

/// Sink the pool invokes when frames arrive for a registered subscription.
/// Reference type with `@Sendable` closures so a single sink can be shared
/// across every relay a subscription fans out to. Callbacks are invoked from
/// the owning `RelayConn` actor; do cheap, thread-safe work in them (the
/// existing consumers dedupe under a lock and yield to an `AsyncStream`).
final class RelaySink: @unchecked Sendable {
    let onEvent: @Sendable (_ event: NostrEvent, _ relayUrl: String) -> Void
    let onEose: @Sendable (_ relayUrl: String) -> Void
    let onClosed: @Sendable (_ relayUrl: String, _ reason: String) -> Void
    let onAuth: @Sendable (_ relayUrl: String) -> Void
    /// The relay sent an event the app blocks. Only its id and date are passed on.
    let onBlocked: @Sendable (_ id: String, _ createdAt: Int) -> Void

    init(
        onEvent: @escaping @Sendable (_ event: NostrEvent, _ relayUrl: String) -> Void,
        onEose: @escaping @Sendable (_ relayUrl: String) -> Void = { _ in },
        onClosed: @escaping @Sendable (_ relayUrl: String, _ reason: String) -> Void = { _, _ in },
        onAuth: @escaping @Sendable (_ relayUrl: String) -> Void = { _ in },
        onBlocked: @escaping @Sendable (_ id: String, _ createdAt: Int) -> Void = { _, _ in }
    ) {
        self.onEvent = onEvent
        self.onEose = onEose
        self.onClosed = onClosed
        self.onAuth = onAuth
        self.onBlocked = onBlocked
    }
}

/// One persistent, multiplexed WebSocket to a single relay. Every REQ for this
/// relay — feed, engagement, profiles, notifications, DMs — rides this one
/// connection, keyed by subscription id, instead of each opening its own
/// socket. A single receive loop demultiplexes incoming frames back to the
/// per-sub sinks; a single reconnect loop with backoff survives drops and
/// re-issues every active REQ on reconnect (and after NIP-42 AUTH).
actor RelayConn {
    let urlString: String
    /// Every request here is this account's, and only it logs in.
    private let account: String?
    private let logins: RelayLogins
    private let url: URL
    private let session: URLSession
    private var ws: URLSessionWebSocketTask?
    private var connected = false
    /// `connected` is set when dialing starts. This one waits for a frame to get
    /// through, so it means the relay really is reachable.
    private(set) var isOpen = false
    /// subId -> (REQ frame to (re)send, sink to deliver frames to).
    private var subs: [String: (req: String, sink: RelaySink)] = [:]
    private var runLoop: Task<Void, Never>?
    private var attempt = 0
    /// Consecutive connect/receive failures with zero events in between.
    /// Drives the circuit breaker so a dead relay stops being re-dialed.
    private var consecutiveFailures = 0
    private let waits: RelayWaits
    /// The wait before the next connection, while there is one.
    private var pause: Task<Void, Never>?
    /// Skip the wait before the next connection.
    private var hurry = false
    /// When the connection that isn't open yet was started.
    private var dialed = Date()
    private(set) var lastActive = Date()
    /// NIP-42 state. One AUTH per connection: some relays (damus.io) send
    /// a fresh challenge for every REQ, and signing each one floods a
    /// remote signer with kind-22242 requests. After this connection has
    /// authed, later challenges on the same socket just re-issue the REQs.
    private var didAuthThisConnection = false
    /// Auth event ids sent but not yet answered by the relay's OK frame.
    private var pendingAuthEventIds: Set<String> = []
    /// Recent AUTH sign timestamps for the per-relay rate limit.
    private var authSignTimes: [Date] = []
    private static let authSignMinInterval: TimeInterval = 10

    init(url: URL, account: String?, logins: RelayLogins, session: URLSession, waits: RelayWaits) {
        self.waits = waits
        self.url = url
        self.account = account
        self.logins = logins
        self.urlString = url.absoluteString
        self.session = session
    }

    var subCount: Int { subs.count }

    func addSub(id: String, req: String, sink: RelaySink, reconnectNow: Bool = false) {
        subs[id] = (req, sink)
        lastActive = Date()
        // If already connected, issue the REQ immediately; otherwise the run
        // loop will send it on (re)connect.
        if connected, let ws { Task { try? await ws.send(.string(req)) } }
        if reconnectNow, !isOpen {
            if let ws {
                if Date().timeIntervalSince(dialed) >= waits.opening { redial(ws) }
            } else {
                hurry = true
                pause?.cancel()
            }
        }
        ensureRunLoop()
    }

    /// Starts a connection that hasn't opened again. When a relay refuses one, iOS reports no
    /// error: it holds on to it until the phone's network changes (`waitsForConnectivity`). So
    /// without this, a relay that's back would never be reached.
    private func redial(_ socket: URLSessionWebSocketTask) {
        guard ws === socket, !isOpen else { return }
        hurry = true
        socket.cancel(with: .normalClosure, reason: nil)
    }

    /// Waits before the next connection, unless `hurry`.
    private func wait(_ seconds: TimeInterval) async {
        guard !hurry, !Task.isCancelled else { return }
        let pause = Task { _ = try? await Task.sleep(for: .seconds(seconds)) }
        self.pause = pause
        await withTaskCancellationHandler { await pause.value } onCancel: { pause.cancel() }
        self.pause = nil
    }

    func removeSub(id: String) {
        guard subs[id] != nil else { return }
        subs.removeValue(forKey: id)
        lastActive = Date()
        if connected, let ws {
            let closeMsg = "[\"CLOSE\",\"\(id)\"]"
            Task { try? await ws.send(.string(closeMsg)) }
        }
    }

    /// Re-broadcast a sub's REQ on the live socket — defeats silent server-side
    /// subscription drops the WebSocket itself doesn't surface as an error.
    func resend(id: String) {
        guard connected, let ws, let sub = subs[id] else { return }
        Task { try? await ws.send(.string(sub.req)) }
    }

    /// Tear the connection down completely (pool eviction / shutdown).
    func shutdown() {
        runLoop?.cancel()
        runLoop = nil
        ws?.cancel(with: .normalClosure, reason: nil)
        ws = nil
        connected = false
        isOpen = false
        subs.removeAll()
    }

    private func ensureRunLoop() {
        guard runLoop == nil else { return }
        runLoop = Task { [weak self] in await self?.run() }
    }

    private func run() async {
        while !Task.isCancelled {
            // Nothing to listen for — let the loop end; `addSub` restarts it.
            if subs.isEmpty { runLoop = nil; return }

            // Circuit breaker: after several straight failures, wait longer so a
            // dead/unreachable relay stops churning connect attempts.
            if consecutiveFailures >= 5 {
                await wait(waits.afterFiveFailures)
                if Task.isCancelled || subs.isEmpty { runLoop = nil; return }
            }

            hurry = false
            let socket = session.webSocketTask(with: url)
            ws = socket
            socket.resume()
            dialed = Date()
            let again = Task { [weak self, waits] in
                try? await Task.sleep(for: .seconds(waits.unopened))
                if !Task.isCancelled { await self?.redial(socket) }
            }
            defer { again.cancel() }
            connected = true
            didAuthThisConnection = false
            pendingAuthEventIds.removeAll()

            // (Re)issue every active REQ on this fresh socket.
            for (_, sub) in subs {
                if (try? await socket.send(.string(sub.req))) != nil { isOpen = true }
            }

            let hadError = await receiveLoop(socket)
            connected = false
            isOpen = false
            ws = nil
            socket.cancel(with: .normalClosure, reason: nil)

            if Task.isCancelled || subs.isEmpty { runLoop = nil; return }

            if hadError {
                consecutiveFailures += 1
                let delay = min(waits.longest, waits.first * pow(2.0, Double(attempt)))
                attempt += 1
                await wait(delay)
            }
        }
        runLoop = nil
    }

    /// Returns true if the socket ended on an error (so the caller backs off).
    private func receiveLoop(_ socket: URLSessionWebSocketTask) async -> Bool {
        var lastChallenge: String?
        while !Task.isCancelled {
            let msg: URLSessionWebSocketTask.Message
            do {
                msg = try await socket.receive()
            } catch {
                return true
            }
            guard case .string(let text) = msg,
                  let data = text.data(using: .utf8),
                  let arr = try? JSONSerialization.jsonObject(with: data) as? [Any],
                  let type = arr.first as? String else { continue }

            switch type {
            case "EVENT":
                guard arr.count >= 3,
                      let subId = arr[1] as? String,
                      let obj = arr[2] as? [String: Any],
                      let event = NostrEvent(json: obj),
                      let sub = subs[subId] else { continue }
                // Accounts the app blocks for everyone never reach a screen or the disk.
                if MuteRepository.isAppBlocked(event: event) {
                    sub.sink.onBlocked(event.id, event.createdAt)
                    continue
                }
                attempt = 0
                consecutiveFailures = 0
                lastActive = Date()
                let eid = event.id
                PantryPosts.shared.arrived(event, from: urlString)
                await MainActor.run { NoteSourceTracker.shared.record(eventId: eid, relayUrl: urlString) }
                sub.sink.onEvent(event, urlString)

            case "EOSE":
                guard arr.count >= 2, let subId = arr[1] as? String, let sub = subs[subId] else { continue }
                consecutiveFailures = 0
                sub.sink.onEose(urlString)

            case "CLOSED":
                guard arr.count >= 2, let subId = arr[1] as? String else { continue }
                let reason = arr.count >= 3 ? (arr[2] as? String ?? "") : ""
                if reason.lowercased().contains("auth-required") {
                    // NIP-42: don't tear the sub down — the AUTH branch replays
                    // the REQ on the same socket once we've signed the challenge.
                    // Surface the challenge so callers like Nourish can treat
                    // an unexpected AUTH on a public filter as an error.
                    if let sub = subs[subId] { sub.sink.onAuth(urlString) }
                    continue
                }
                if let sub = subs[subId] {
                    sub.sink.onClosed(urlString, reason)
                    subs.removeValue(forKey: subId)
                }

            case "AUTH":
                guard arr.count >= 2, let challenge = arr[1] as? String else { continue }
                lastChallenge = challenge
                for (_, sub) in subs { sub.sink.onAuth(urlString) }
                // One AUTH per connection (see field docs). If the relay keeps
                // challenging after we authed, replaying the REQs is the right
                // response; signing again would only flood the signer.
                if didAuthThisConnection {
                    // REQs were already replayed when the first AUTH landed;
                    // re-replaying on every later challenge is a feedback
                    // loop on relays that challenge per REQ.
                    continue
                }
                // Rate limit: at most one AUTH sign per relay per interval.
                // Keep only stamps INSIDE the window; a recent sign blocks.
                authSignTimes = authSignTimes.filter {
                    Date().timeIntervalSince($0) <= Self.authSignMinInterval
                }
                guard authSignTimes.isEmpty else { continue }
                authSignTimes.append(Date())
                didAuthThisConnection = true
                let relayUrl = urlString
                let account = account, logins = logins
                Task { [weak self] in
                    let authEventId = await RelayPool.respondToAuthChallenge(
                        challenge: challenge, urlString: relayUrl, ws: socket, account: account, logins: logins
                    )
                    await self?.noteAuthSent(authEventId)
                    if authEventId != nil { await self?.reissueAfterAuth(on: socket) }
                }

            case "OK":
                guard arr.count >= 3,
                      let okEventId = arr[1] as? String,
                      let accepted = arr[2] as? Bool else { continue }
                if pendingAuthEventIds.remove(okEventId) != nil {
                    if accepted {
                        didAuthThisConnection = true
                    } else {
                        // The relay rejected the AUTH. Re-arm so a later
                        // challenge can retry once, but the rate limit keeps
                        // this from looping hot. Log the relay's reason.
                        let reason = (arr.count >= 4 ? arr[3] as? String : nil) ?? ""
                        didAuthThisConnection = false
                        relayPoolLog.notice("AUTH rejected by \(self.urlString, privacy: .public): \(reason, privacy: .public)")
                    }
                }

            default:
                // NOTICE / EOSE-for-unknown-sub — ignored on the sub path.
                _ = lastChallenge
                continue
            }
        }
        return false
    }

    /// Record the auth event id we just sent so the matching OK frame can
    /// confirm or refute acceptance.
    private func noteAuthSent(_ authEventId: String?) {
        guard let authEventId else {
            // Not signed (no key, signer refused, another account). Re-arm so a
            // later challenge can retry after the rate-limit window.
            didAuthThisConnection = false
            return
        }
        pendingAuthEventIds.insert(authEventId)
    }

    /// Re-issue every REQ now that the connection is authed — but only if
    /// `socket` is still the live one (it may have dropped while signing).
    private func reissueAfterAuth(on socket: URLSessionWebSocketTask) async {
        guard connected, ws === socket else { return }
        for (_, sub) in subs { try? await socket.send(.string(sub.req)) }
    }
}

/// How long a relay that failed is left alone, in seconds. Tests use shorter waits.
nonisolated struct RelayWaits: Sendable {
    /// After the first failure. It doubles with each one after that.
    var first: TimeInterval = 1
    var longest: TimeInterval = 30
    /// On top of that, after five failures in a row.
    var afterFiveFailures: TimeInterval = 60
    /// A connection that isn't open after this long is started again.
    var unopened: TimeInterval = 60
    /// The same when a person is waiting. Before that, it may just be slow, and starting it again
    /// loses what it did so far: a relay that needs longer than this would never open.
    var opening: TimeInterval = 10
}

/// Process-wide pool of persistent relay connections. Replaces the old model
/// where every `RelayPool.query`/`subscribe` opened a brand-new `URLSession`
/// and WebSocket per relay — which, during scroll, exhausted the OS network-
/// flow budget (`NECP_CLIENT_ACTION_ADD_FLOW … [12: Cannot allocate memory]`)
/// and starved the main thread. Now one socket per relay is reused across all
/// subscriptions, total connections are capped, and dead relays are not
/// re-dialed forever.
///
/// Accounts never share a connection: a relay can link everything on one that's
/// logged in.
actor RelayConnectionPool {
    static let shared = RelayConnectionPool(logins: .shared)

    private struct Key: Hashable {
        let url: String
        let account: String?
    }

    /// One session for every relay WebSocket. `URLSession` is heavyweight and
    /// meant to be long-lived; the old per-call instantiation was a big part of
    /// the resource blowup.
    private let session: URLSession

    /// Hard ceiling on simultaneous relay connections. The user's follows graph
    /// can route to hundreds of distinct relays; without a cap, scroll-time
    /// outbox routing opens a connection to every one. Idle connections are
    /// evicted LRU to stay under this. 96 holds the feed's relay set
    /// (`FeedViewModel.maxPoolRelays` = 72 + a couple indexer fallbacks) plus
    /// headroom for DM inbox / notification / transient profile-thread-quote
    /// scoped subs (most of which multiplex over the feed's relays anyway). This
    /// must stay comfortably above `maxPoolRelays` — otherwise the feed alone
    /// exceeds the cap and evicts its own relays as other subs register. Still
    /// orders of magnitude below the per-process network-flow limit the old
    /// per-call socket model blew past; the jank came from ephemeral churn, not
    /// the steady-state count. The cap is SOFT for the active user-selected relay
    /// feed (`register(…, bypassConnectionCap: true)`): that one explicit choice
    /// must always connect, so it overflows the cap when nothing is idle to evict;
    /// the 30s idle reaper then shrinks the pool back under the cap.
    private let maxConnections = 96
    /// Close connections that have had no subscribers for this long.
    private let idleTTL: TimeInterval = 45

    nonisolated let logins: RelayLogins
    private let waits: RelayWaits
    /// Set by `accountChanged`. Other accounts' connections close once unused.
    private var activeAccount: String?
    private var conns: [Key: RelayConn] = [:]
    /// Number of active subscriptions referencing the connection.
    private var relayRefCount: [Key: Int] = [:]
    /// Last time a sub was added/removed (LRU eviction key).
    private var relayTouched: [Key: Date] = [:]
    /// subId -> the connections it was registered on (for deregister).
    private var subToRelays: [String: [Key]] = [:]
    /// subIds whose `deregister` raced ahead of their `register` (the two are spawned as
    /// separate unstructured Tasks with no ordering guarantee). `register` consults and
    /// clears this at the end so a cancel-before-register can't leak a pinned subscription.
    private var cancelledSubs: Set<String> = []
    private var reaper: Task<Void, Never>?

    init(logins: RelayLogins, waits: RelayWaits = RelayWaits()) {
        self.logins = logins
        self.waits = waits
        let cfg = URLSessionConfiguration.default
        // Matches the old per-call `.default` behavior. A genuinely dropped
        // socket errors immediately (TCP RST/FIN) and triggers reconnect; this
        // request timeout is just the half-open backstop. Resource timeout is
        // infinite because these WebSockets are intentionally long-lived.
        cfg.timeoutIntervalForRequest = 60
        cfg.timeoutIntervalForResource = .infinity
        cfg.waitsForConnectivity = true
        session = URLSession(configuration: cfg)
    }

    /// Register a multiplexed subscription. `relays` is an ORDERED list of
    /// (relay, REQ frame) — callers build the frame so the pool stays filter-
    /// agnostic, and pass relays in priority order (e.g. the feed's score-sorted
    /// set) so that under the connection cap the highest-priority relays win.
    /// Duplicate relays within the list are collapsed. Relays that can't be
    /// connected under the cap are skipped — the subscription still works on the
    /// rest — UNLESS `bypassConnectionCap` is set, in which case every relay is
    /// guaranteed a connection (evicting an idle conn first, else temporarily
    /// overflowing the cap). Reserved for the active user-selected relay feed,
    /// which is a single explicit choice that must always connect.
    ///
    /// `account` is the one the request belongs to (`RelayLogins.requestAccount`). Take it
    /// when the request starts: by the time this runs, another one may be active.
    ///
    /// `reconnectNow`: a relay that failed is normally left alone for up to 90 seconds.
    /// Set it when a person is waiting for the answer, so a relay that's back is used
    /// at once. Leave it off for the feed and other work nobody asked for: the wait is
    /// what keeps dead relays from being tried over and over.
    ///
    /// Returns the number of relays actually registered. Can be less than
    /// `relays.count` (or zero) when the connection cap refuses new sockets.
    @discardableResult
    func register(subId: String, relays: [(url: URL, req: String)], account: String?, sink: RelaySink,
                  bypassConnectionCap: Bool = false, reconnectNow: Bool = false) async -> Int {
        startReaperIfNeeded()
        // The same id again, for another account. The old one would stay open on its
        // own connection.
        if let old = subToRelays[subId]?.filter({ $0.account != account }), !old.isEmpty {
            subToRelays[subId] = nil
            await release(subId, on: old)
        }
        #if DEBUG
        let connsBefore = conns.count
        #endif
        var registered: [Key] = []
        var seenInThisSub = Set<String>()
        for entry in relays {
            let urlString = entry.url.absoluteString
            guard seenInThisSub.insert(urlString).inserted else { continue }
            let key = Key(url: urlString, account: account)
            guard let conn = connection(for: key, url: entry.url, bypassCap: bypassConnectionCap) else { continue }
            // Counted before waiting, so it isn't closed as unused meanwhile.
            relayRefCount[key, default: 0] += 1
            relayTouched[key] = Date()
            registered.append(key)
            await conn.addSub(id: subId, req: entry.req, sink: sink, reconnectNow: reconnectNow)
        }
        subToRelays[subId] = registered
        #if DEBUG
        // Catch scroll-triggered connection storms: a burst of `q-…` (one-shot
        // query / quoted-note / repost) registers each opening many NEW sockets
        // is the fingerprint of the freeze.
        relayPoolLog.log("register sub=\(subId, privacy: .public) requested=\(relays.count, privacy: .public) registered=\(registered.count, privacy: .public) newConns=\(self.conns.count - connsBefore, privacy: .public) liveConns=\(self.conns.count, privacy: .public) bypass=\(bypassConnectionCap, privacy: .public)")
        #endif
        // A `cancel()` may have raced ahead of this register (its deregister ran while we
        // were awaiting `addSub`, or before this Task was even scheduled). If so, tear down
        // now — otherwise the subscription stays pinned forever (refcount never hits 0),
        // which is exactly the kind of leaked no-`since` stream that caused regression #266.
        if cancelledSubs.remove(subId) != nil {
            await deregister(subId: subId)
            return 0
        }
        return registered.count
    }

    func deregister(subId: String) async {
        guard let relays = subToRelays.removeValue(forKey: subId) else {
            // `register` hasn't populated `subToRelays` yet (no ordering between the two
            // Tasks). Record the cancellation so `register` tears itself down on completion.
            cancelledSubs.insert(subId)
            return
        }
        await release(subId, on: relays)
    }

    private func release(_ subId: String, on relays: [Key]) async {
        for key in relays {
            if let conn = conns[key] { await conn.removeSub(id: subId) }
            let n = (relayRefCount[key] ?? 1) - 1
            relayRefCount[key] = max(0, n)
            relayTouched[key] = Date()
            if let activeAccount, key.account != activeAccount { closeIfUnused(key) }
        }
    }

    /// Closes the connections no other account's request is still using. The rest close
    /// when those requests end, and don't log in again.
    func accountChanged(to account: String?) {
        activeAccount = account
        for key in Array(conns.keys) where key.account != account { closeIfUnused(key) }
    }

    private func closeIfUnused(_ key: Key) {
        guard (relayRefCount[key] ?? 0) == 0 else { return }
        if let conn = conns.removeValue(forKey: key) { Task { await conn.shutdown() } }
        relayRefCount[key] = nil
        relayTouched[key] = nil
    }

    /// For tests.
    var connectionCount: Int { conns.count }

    /// Which of a subscription's relays have an open connection right now. Relays
    /// skipped at the connection cap are never among them.
    func openRelays(subId: String) async -> Set<String> {
        var open = Set<String>()
        for key in subToRelays[subId] ?? [] {
            if let conn = conns[key], await conn.isOpen { open.insert(key.url) }
        }
        return open
    }

    func resend(subId: String) async {
        guard let relays = subToRelays[subId] else { return }
        for key in relays {
            if let conn = conns[key] { await conn.resend(id: subId) }
        }
    }

    /// Get-or-create a connection for `key`, evicting the least-recently-
    /// used idle connection if at the cap. Returns nil only when the cap is hit
    /// and nothing is idle to evict — unless `bypassCap`, where we still evict an
    /// idle conn if one exists (keeping the pool bounded when possible) but
    /// otherwise overflow the cap rather than refuse the connection.
    private func connection(for key: Key, url: URL, bypassCap: Bool = false) -> RelayConn? {
        if let existing = conns[key] { return existing }
        if conns.count >= maxConnections, !evictOneIdle(), !bypassCap {
            return nil
        }
        let conn = RelayConn(url: url, account: key.account, logins: logins, session: session, waits: waits)
        conns[key] = conn
        return conn
    }

    /// Evict the oldest idle (zero-subscriber) connection. Returns false if none
    /// are idle (every connection is in active use).
    @discardableResult
    private func evictOneIdle() -> Bool {
        let idle = conns.keys.filter { (relayRefCount[$0] ?? 0) == 0 }
        guard let victim = idle.min(by: { (relayTouched[$0] ?? .distantPast) < (relayTouched[$1] ?? .distantPast) }) else {
            return false
        }
        if let conn = conns.removeValue(forKey: victim) {
            Task { await conn.shutdown() }
        }
        relayRefCount[victim] = nil
        relayTouched[victim] = nil
        return true
    }

    private func startReaperIfNeeded() {
        guard reaper == nil else { return }
        reaper = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(30))
                await self?.reapIdle()
            }
        }
    }

    private func reapIdle() {
        let now = Date()
        for urlString in conns.keys where (relayRefCount[urlString] ?? 0) == 0 {
            let touched = relayTouched[urlString] ?? .distantPast
            if now.timeIntervalSince(touched) >= idleTTL {
                if let conn = conns.removeValue(forKey: urlString) {
                    Task { await conn.shutdown() }
                }
                relayRefCount[urlString] = nil
                relayTouched[urlString] = nil
            }
        }
    }
}
