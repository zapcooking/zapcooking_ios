import Foundation

/// Where the resolver looks a target event up. A protocol rather than stored
/// closures so tests can count requests.
@MainActor
protocol NotificationTargetSource: AnyObject {
    /// Events already on this device, by id.
    func localEvents(ids: [String]) async -> [NostrEvent]
    /// One relay request for `ids`. Called at most once per batch.
    func remoteEvents(ids: [String]) async -> [NostrEvent]
}

/// Production source: `EventStore`, then one `ids` REQ across `relays`.
@MainActor
final class RelayNotificationTargetSource: NotificationTargetSource {
    /// Kept current by `NotificationsViewModel` as its relay sets resolve.
    var relays: [String] = []
    private let timeout: TimeInterval

    init(timeout: TimeInterval = 6) {
        self.timeout = timeout
    }

    func localEvents(ids: [String]) async -> [NostrEvent] {
        await EventStore.shared.eventsByIds(ids)
    }

    func remoteEvents(ids: [String]) async -> [NostrEvent] {
        guard !relays.isEmpty, !ids.isEmpty else { return [] }
        let filter = NostrFilter(ids: ids, limit: ids.count)
        return await RelayPool.query(relays: relays, filter: filter, timeout: timeout)
    }
}

/// Finds out, in the background, whether the target of a turned-away
/// reaction / repost / zap / vote is one of the user's own events.
///
/// `NotificationRepository.ingest` returns false at once for engagement that
/// names me in a `p` tag but targets an event id it does not know. It hands
/// the event here. Targets are looked up on disk first, then in one relay
/// request per batch. When a target turns out to be mine its id is added to
/// `selfEventIds` and the waiting events go back through `ingest`, so every
/// gate judges them exactly as it would a fresh delivery.
///
/// Bounds, all of which hold however many events arrive:
/// - a target id is asked for at most once while it waits, however many
///   events name it;
/// - a target that resolved to someone else is remembered in a bounded
///   negative cache and never asked for again;
/// - a target no relay returned is not asked for again until `retryAfter`
///   has passed;
/// - a backlog of N unknown targets costs at most `ceil(N / batchSize)`
///   relay requests, one in flight at a time.
///
/// The target event itself is never put into the repository's `eventCache`:
/// the hellthread reference check reads that cache, and the user's own notes
/// have never been in it.
@MainActor
final class NotificationTargetResolver {

    nonisolated struct Pending {
        let event: NostrEvent
        let relayUrl: String
        let isFromDmRelay: Bool
        let isPrivate: Bool
        let persist: Bool
    }

    nonisolated struct Limits {
        /// Ids per relay request.
        var batchSize = 50
        /// Distinct targets waiting at once. Beyond this an event is simply
        /// not queued; it took no seen slot, so its next delivery tries again.
        var maxWaitingTargets = 300
        /// Events held per target.
        var maxEventsPerTarget = 20
        /// Size of the not-mine cache, and of the not-found list.
        var negativeCap = 2000
        /// How long a target no relay returned is left alone.
        var retryAfter: TimeInterval = 600
        /// Pause before a batch is sent, so a burst lands in one request.
        var debounce: Duration = .milliseconds(400)
    }

    let me: String
    private let limits: Limits
    private let source: NotificationTargetSource
    private weak var repository: NotificationRepository?
    private let now: () -> Date

    /// target id → events waiting on it. A key stays here while its batch is
    /// in flight, so a re-delivery during the request joins it instead of
    /// starting another.
    private var waiting: [String: [Pending]] = [:]
    /// Target ids not yet sent, oldest first.
    private var queue: [String] = []
    private var notMine: Set<String> = []
    private var notMineOrder: [String] = []
    private var notFoundUntil: [String: Date] = [:]
    private var notFoundOrder: [String] = []
    private var drainTask: Task<Void, Never>?

    /// Relay requests sent so far.
    private(set) var remoteRequestCount = 0

    init(
        me: String,
        repository: NotificationRepository,
        source: NotificationTargetSource,
        limits: Limits = Limits(),
        now: @escaping () -> Date = Date.init
    ) {
        self.me = me
        self.repository = repository
        self.source = source
        self.limits = limits
        self.now = now
    }

    /// Queue `targetId` for a lookup and hold `pending` until it resolves.
    func enqueue(targetId: String, pending: Pending) {
        guard !targetId.isEmpty, !notMine.contains(targetId) else { return }
        if let until = notFoundUntil[targetId] {
            if now() < until { return }
            notFoundUntil[targetId] = nil
        }
        if var held = waiting[targetId] {
            if held.count < limits.maxEventsPerTarget,
               !held.contains(where: { $0.event.id == pending.event.id }) {
                held.append(pending)
                waiting[targetId] = held
            }
            return
        }
        guard waiting.count < limits.maxWaitingTargets else { return }
        waiting[targetId] = [pending]
        queue.append(targetId)
        scheduleDrain()
    }

    /// Resolves when nothing is queued or in flight.
    func waitUntilIdle() async {
        while let task = drainTask {
            await task.value
        }
    }

    func cancel() {
        drainTask?.cancel()
        drainTask = nil
        waiting = [:]
        queue = []
    }

    // MARK: - Draining

    private func scheduleDrain() {
        guard drainTask == nil else { return }
        drainTask = Task { [weak self, debounce = limits.debounce] in
            try? await Task.sleep(for: debounce)
            guard let self, !Task.isCancelled else { return }
            await self.drain()
            self.drainTask = nil
            if !self.queue.isEmpty { self.scheduleDrain() }
        }
    }

    private func drain() async {
        while !queue.isEmpty, !Task.isCancelled {
            let batch = Array(queue.prefix(limits.batchSize))
            queue.removeFirst(batch.count)
            let wanted = Set(batch)

            var found: [String: NostrEvent] = [:]
            for event in await source.localEvents(ids: batch) where wanted.contains(event.id) {
                found[event.id] = event
            }
            let missing = batch.filter { found[$0] == nil }
            if !missing.isEmpty {
                remoteRequestCount += 1
                // A relay's answer decides whose event this is, so it has to
                // be the author's: id and signature are checked. Relay output
                // is unverified elsewhere in the app.
                for event in await source.remoteEvents(ids: missing)
                where wanted.contains(event.id) && found[event.id] == nil && event.hasValidSignature() {
                    found[event.id] = event
                }
            }
            if Task.isCancelled { return }

            for id in batch {
                let held = waiting.removeValue(forKey: id) ?? []
                guard let target = found[id] else {
                    rememberNotFound(id)
                    continue
                }
                guard target.pubkey == me else {
                    rememberNotMine(id)
                    continue
                }
                deliver(target: target, held: held)
            }
        }
    }

    private func deliver(target: NostrEvent, held: [Pending]) {
        guard let repository,
              repository.learnSelfEvent(id: target.id, createdAt: target.createdAt, owner: me) else { return }
        for pending in held {
            _ = repository.ingest(
                pending.event,
                relayUrl: pending.relayUrl,
                isFromDmRelay: pending.isFromDmRelay,
                isPrivate: pending.isPrivate,
                persist: pending.persist
            )
        }
        // A reply that arrived before its parent was known sits as a mention.
        repository.reclassifyKind1Mentions()
    }

    private func rememberNotMine(_ id: String) {
        guard notMine.insert(id).inserted else { return }
        notMineOrder.append(id)
        if notMineOrder.count > limits.negativeCap {
            let drop = notMineOrder.count - limits.negativeCap
            for old in notMineOrder.prefix(drop) { notMine.remove(old) }
            notMineOrder.removeFirst(drop)
        }
    }

    private func rememberNotFound(_ id: String) {
        if notFoundUntil[id] == nil { notFoundOrder.append(id) }
        notFoundUntil[id] = now().addingTimeInterval(limits.retryAfter)
        if notFoundOrder.count > limits.negativeCap {
            let drop = notFoundOrder.count - limits.negativeCap
            for old in notFoundOrder.prefix(drop) { notFoundUntil[old] = nil }
            notFoundOrder.removeFirst(drop)
        }
    }
}
