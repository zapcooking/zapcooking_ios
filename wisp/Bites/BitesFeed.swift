import Foundation

/// One clip in the feed. `relays` are the ones it was seen on, for links.
nonisolated struct Bite: Identifiable, Sendable {
    let id: String
    let event: NostrEvent
    let relays: [String]
}

nonisolated struct BitesState: Sendable {
    var bites: [Bite] = []
    var loading = true
    /// Every relay has been read to the end, or given up on.
    var done = false
    /// At least one relay has answered.
    var answered = false
}

/// The Bites feed: reads every relay on its own, page by page, and keeps the newest version of
/// each qualifying clip. Follows the website's `src/lib/bites/feed.ts`.
///
/// - A slow or dead relay never holds back the others: a page waits at most `grace` once one
///   relay has answered, and late answers are added after.
/// - Before a clip is shown, the same relays are asked for a newer version (it may have lost
///   its cooking tag) and for the creator's deletion.
/// - A kind 22 clip goes when its creator's 34236 copy of the same video was deleted, hidden
///   or got a content warning, so those copies are looked for too.
///
/// An actor, so sorting a few hundred clips never holds up the screen. Call `stop` when done.
actor BitesFeed {
    nonisolated struct Source: Sendable {
        let url: String
        let tags: [String]
    }

    static let sources = ["wss://nos.lol", "wss://relay.nostr.net", "wss://relay.primal.net", "wss://nostr.wine"]
        .map { Source(url: $0, tags: BiteRules.cookingTags) }
        // Answers for this tag alone; asked for several at once it returns nothing.
        + [Source(url: "wss://relay.divine.video", tags: ["foodstr"])]

    static let pageSize = 100
    private static let pageTimeout: TimeInterval = 8
    private static let checkTimeout: TimeInterval = 4
    private static let checkBatch = 20
    private static let maxCopies = 200
    private static let maxFailures = 2

    private final class Relay {
        let source: Source
        var until: Int
        var oldest = Int.max
        var failures = 0
        var answered = false
        var finished = false
        var reading: Task<Void, Never>?

        init(_ source: Source, until: Int) {
            self.source = source
            self.until = until
        }
    }

    /// Several relays asked at once. It's over when all are done, or one has answered and
    /// the rest had a moment.
    private final class Round {
        private var waiting: Int
        private var answered = false
        private(set) var over = false
        private var wake: CheckedContinuation<Void, Never>?

        init(_ waiting: Int) {
            self.waiting = waiting
            over = waiting == 0
        }

        /// True for the first answer, when the moment starts.
        func done(answered now: Bool) -> Bool {
            waiting -= 1
            if waiting == 0 { finish() }
            guard now, !answered, !over else { return false }
            answered = true
            return true
        }

        func finish() {
            over = true
            wake?.resume()
            wake = nil
        }

        func wait(_ continuation: CheckedContinuation<Void, Never>) {
            if over { continuation.resume() } else { wake = continuation }
        }
    }

    /// Every new state, the newest one only when several are waiting. For one listener.
    nonisolated let states: AsyncStream<BitesState>
    private let publish: AsyncStream<BitesState>.Continuation
    private(set) var state = BitesState()

    private let ask: BiteAsk
    private let now: @Sendable () -> Int
    private let grace: TimeInterval
    private var hidden: HiddenBites
    private let relays: [Relay]
    /// By clip, then by id. Signatures are checked before anything gets here.
    private var versions: [String: [String: NostrEvent]] = [:]
    /// By who asked, then by id.
    private var deletions: [String: [String: NostrEvent]] = [:]
    private var seenOn: [String: [String]] = [:]
    /// Clip to the version already checked for deletions and newer copies.
    private var checked: [String: String] = [:]
    /// Once shown, a clip stays, however late a slow relay joins in.
    private var shown = Set<String>()

    private var working: Task<Void, Never>?
    private var checking: Task<Void, Never>?
    private var tasks: [Int: Task<Void, Never>] = [:]
    private var lastTask = 0
    private var stopped = false

    init(
        hidden: HiddenBites,
        sources: [Source] = BitesFeed.sources,
        now: @escaping @Sendable () -> Int = { Int(Date().timeIntervalSince1970) },
        grace: TimeInterval = 1.5,
        ask: @escaping BiteAsk
    ) {
        self.hidden = hidden
        self.now = now
        self.grace = grace
        self.ask = ask
        let until = now() + BiteRules.maxFutureSeconds
        relays = sources.map { Relay($0, until: until) }
        (states, publish) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1))
    }

    /// Ends everything that's still being read. Nothing changes after this.
    func stop() {
        stopped = true
        for task in tasks.values { task.cancel() }
        publish.finish()
    }

    /// The hidden list can arrive after the clips, or change while they're showing.
    func hide(_ list: HiddenBites) async {
        guard list != hidden else { return }
        hidden = list
        // Clips from an answer that was never finished show too.
        guard !versions.isEmpty else { return }
        // What was taken away goes at once; what it uncovers is checked first.
        emit()
        await check()
        emit()
    }

    /// Reads on until `count` more clips are showing or there are no more.
    func more(_ count: Int) async {
        if let working { return await working.value }
        guard !stopped else { return }
        let task = run { feed in await feed.readOn(count) }
        working = task
        await task.value
    }

    private func readOn(_ count: Int) async {
        let target = visible().count + count
        emit()
        while !stopped, !isDone, visible().count < target { await readPage() }
        working = nil
        emit()
    }

    private var isDone: Bool { relays.allSatisfy { $0.finished && $0.reading == nil } }

    private func emit() {
        guard !stopped else { return }
        state = BitesState(
            bites: visible(), loading: working != nil, done: isDone, answered: relays.contains(where: \.answered)
        )
        publish.yield(state)
    }

    /// A task that `stop` ends.
    private func run(_ work: @escaping @Sendable (isolated BitesFeed) async -> Void) -> Task<Void, Never> {
        lastTask += 1
        let id = lastTask
        let task = Task {
            await work(self)
            tasks[id] = nil
        }
        tasks[id] = task
        return task
    }

    // MARK: - Reading pages

    private func readPage() async {
        let asked = relays.indices.filter { !relays[$0].finished || relays[$0].reading != nil }
        let round = Round(asked.count)
        for index in asked {
            // A slow relay may still be at its last page.
            let read = relays[index].reading ?? run { feed in
                await feed.read(feed.relays[index])
                feed.relays[index].reading = nil
            }
            relays[index].reading = read
            follow(round, read) { feed in feed.relays[index].answered }
        }
        await settle(round)
        await check()
        emit()
    }

    /// Counts `task` in for the round. When it ends too late for that, shows what it brought.
    private func follow(_ round: Round, _ task: Task<Void, Never>, answered: @escaping @Sendable (isolated BitesFeed) -> Bool) {
        nonisolated(unsafe) let round = round
        _ = run { feed in
            await task.value
            let late = round.over
            if round.done(answered: answered(feed)) { feed.endSoon(round) }
            guard late, !feed.stopped else { return }
            await feed.check()
            feed.emit()
        }
    }

    private func endSoon(_ round: Round) {
        nonisolated(unsafe) let round = round
        let grace = grace
        _ = run { _ in
            try? await Task.sleep(for: .seconds(grace))
            round.finish()
        }
    }

    private func settle(_ round: Round) async {
        await withCheckedContinuation { round.wait($0) }
    }

    private func read(_ relay: Relay) async {
        let source = relay.source
        let filter = NostrFilter(kinds: BiteRules.clipKinds, tTags: source.tags, limit: Self.pageSize, until: relay.until)
        let page = await ask(source.url, [filter], Self.pageTimeout)
        add(page.events, from: source.url)
        guard page.finished else {
            relay.failures += 1
            if relay.failures >= Self.maxFailures { relay.finished = true }
            return
        }
        relay.failures = 0
        relay.answered = true
        // `until` includes its own second, so the last page repeats that second. A page of only
        // later clips is from a relay that ignores `until`, and would be sent for ever.
        guard let oldest = page.oldest, oldest > 0, oldest <= relay.until, oldest < relay.until || page.count >= Self.pageSize else {
            relay.finished = true
            return
        }
        relay.oldest = min(relay.oldest, oldest)
        relay.until = oldest < relay.until ? oldest : relay.until - 1
    }

    private func add(_ events: [NostrEvent], from url: String) {
        for event in events {
            if seenOn[event.id]?.contains(url) != true { seenOn[event.id, default: []].append(url) }
            if event.kind == 5 {
                deletions[event.pubkey, default: [:]][event.id] = event
            } else {
                versions[BiteRules.clipKey(event), default: [:]][event.id] = event
            }
        }
    }

    // MARK: - What shows

    /// The newest version of each clip, where that version qualifies.
    private func candidates() -> [NostrEvent] {
        let now = now()
        return BiteRules.withoutRepeats(versions.values.compactMap(newest).filter { event in
            BiteRules.whyNot(event, now: now, hidden: hidden) == nil && !isDeleted(event)
                && !copies(of: event).contains { BiteRules.hasWarning($0) || hidden.has($0) || isDeleted($0) }
        })
    }

    private func newest(_ held: [String: NostrEvent]) -> NostrEvent? { held.values.min(by: BiteRules.isNewer) }

    private func isDeleted(_ event: NostrEvent) -> Bool {
        deletions[event.pubkey]?.values.contains { BiteRules.isDeleted(event, by: $0) } == true
    }

    /// For a kind 22 clip: the newest version of its creator's 34236 copies.
    private func copies(of event: NostrEvent) -> [NostrEvent] {
        guard event.kind == BiteRules.plainKind else { return [] }
        return versions.values.filter { held in
            // `isSameVideo` compares the creator too. Asked first, this saves reading every other clip's tags.
            guard let any = held.values.first, any.kind == BiteRules.kind, any.pubkey == event.pubkey else { return false }
            // Any version: the newest may have a new upload of the same clip.
            return held.values.contains { BiteRules.isSameVideo($0, event) }
        }.compactMap(newest)
    }

    private func visible() -> [Bite] {
        // Relays go back at different speeds. Nothing older than the slowest working one has
        // reached is shown yet, or it would arrive out of order.
        let reached = relays.filter { $0.answered && !$0.finished && $0.failures == 0 }.map(\.oldest).max() ?? Int.min
        return candidates().compactMap { event in
            let key = BiteRules.clipKey(event)
            guard checked[key] != nil else { return nil }
            if !shown.contains(key) {
                guard event.createdAt >= reached,
                      copies(of: event).allSatisfy({ checked[BiteRules.clipKey($0)] != nil }) else { return nil }
                shown.insert(key)
            }
            return Bite(id: key, event: event, relays: seenOn[event.id] ?? [])
        }
    }

    // MARK: - The check before showing

    /// One at a time, in the order they were asked for.
    private func check() async {
        guard !stopped else { return }
        let before = checking
        let task = run { feed in
            await before?.value
            await feed.checkAll()
        }
        checking = task
        await task.value
    }

    private func checkAll() async {
        while !stopped {
            let clips = candidates()
            var taken = Set<String>()
            let batch = (clips + clips.flatMap(copies)).filter {
                checked[BiteRules.clipKey($0)] != $0.id && taken.insert($0.id).inserted
            }.prefix(Self.checkBatch)
            if batch.isEmpty { return }
            await checkBatch(Array(batch))
            for event in batch { checked[BiteRules.clipKey(event)] = event.id }
        }
    }

    private func checkBatch(_ batch: [NostrEvent]) async {
        let authors = Array(Set(batch.map(\.pubkey)))
        let addressable = batch.filter { $0.kind == BiteRules.kind }
        let plainAuthors = Array(Set(batch.filter { $0.kind == BiteRules.plainKind }.map(\.pubkey)))
        var filters = [NostrFilter(kinds: [5], authors: authors, eTags: batch.map(\.id))]
        if !addressable.isEmpty {
            filters.append(NostrFilter(kinds: [5], authors: authors, aTags: addressable.map(BiteRules.clipKey)))
            filters.append(NostrFilter(kinds: [BiteRules.kind], authors: authors, dTags: addressable.map(BiteRules.dTag)))
        }
        // Relays can't be asked for a video URL, only for what its creator posted.
        if !plainAuthors.isEmpty {
            filters.append(NostrFilter(kinds: [BiteRules.kind], authors: plainAuthors, limit: Self.maxCopies))
        }

        let round = Round(relays.count)
        let asked = filters
        for relay in relays {
            let url = relay.source.url
            let answer = Answered()
            let task = run { feed in
                let page = await feed.ask(url, asked, Self.checkTimeout)
                feed.add(page.events, from: url)
                answer.finished = page.finished
            }
            follow(round, task) { _ in answer.finished }
        }
        await settle(round)
    }

    /// Only touched from the feed.
    private final class Answered: @unchecked Sendable { var finished = false }
}

/// Asks one relay for events. Every event in an answer has a checked signature. When the task
/// is cancelled it returns at once.
typealias BiteAsk = @Sendable (_ url: String, _ filters: [NostrFilter], _ timeout: TimeInterval) async -> BiteAnswer

nonisolated struct BiteAnswer: Sendable {
    var events: [NostrEvent] = []
    /// The relay said it had sent everything.
    var finished = false
    /// What it sent, including forged and blocked events, which are left out of `events`.
    var count = 0
    /// The date of the oldest of those.
    var oldest: Int?
}

/// Asks on the app's own connections. What's read here goes nowhere else: not into the app's
/// other feeds, and not onto the disk.
struct PoolBiteRelays {
    var pool = RelayConnectionPool.shared
    var logins = RelayLogins.shared
    /// The cook tapped Try again: a relay that failed a moment ago is tried as well.
    var retry = false

    var ask: BiteAsk {
        { url, filters, timeout in await read(url, filters, timeout) }
    }

    private func read(_ url: String, _ filters: [NostrFilter], _ timeout: TimeInterval) async -> BiteAnswer {
        guard let address = RelayPool.wsURL(url) else { return BiteAnswer() }
        // A name of its own for every request: a late answer to one must not end the next.
        let subId = "bites-" + UUID().uuidString.prefix(8).lowercased()
        let inbox = Inbox()
        let (ending, end) = AsyncStream<Bool>.makeStream()
        let sink = RelaySink(
            onEvent: { event, _ in inbox.add(event) },
            onEose: { _ in end.yield(true) },
            onClosed: { _, _ in end.yield(false) },
            onBlocked: { id, date in inbox.addBlocked(id, date) }
        )
        let req = "[\"REQ\",\"\(subId)\",\(filters.map { $0.toJSON() }.joined(separator: ","))]"
        let connections = await pool.register(
            subId: subId, relays: [(url: address, req: req)], account: logins.requestAccount, sink: sink, reconnectNow: retry
        )
        // None when the app has too many connections open already.
        let timer = Task {
            if connections > 0 { try? await Task.sleep(for: .seconds(timeout)) }
            end.finish()
        }
        // Ends without a value when the time is up, or the feed was stopped.
        var finished = false
        for await answer in ending {
            finished = answer
            break
        }
        timer.cancel()
        await pool.deregister(subId: subId)
        let done = finished
        // The app's connections don't check signatures. Not on the main thread: there can be hundreds.
        return await Task.detached { inbox.answer(finished: done) }.value
    }

    /// Collects what the relay sends, from its own thread.
    nonisolated final class Inbox: @unchecked Sendable {
        /// Far more than was asked for: a relay that ignores the limit can't fill the memory.
        static let most = 2_000

        private let lock = NSLock()
        /// By id and signature: a reconnect can send everything twice.
        private var events: [String: NostrEvent] = [:]
        private var dates: [String: Int] = [:]

        func add(_ event: NostrEvent) {
            lock.withLock {
                guard dates.count < Self.most else { return }
                dates[event.id] = event.createdAt
                events[event.id + event.sig] = event
            }
        }

        func addBlocked(_ id: String, _ date: Int) {
            lock.withLock { if dates.count < Self.most { dates[id] = date } }
        }

        func answer(finished: Bool) -> BiteAnswer {
            let (events, dates) = lock.withLock { (self.events, self.dates) }
            return BiteAnswer(
                events: events.values.filter(Self.isGenuine), finished: finished, count: dates.count, oldest: dates.values.min()
            )
        }

        /// Upper case is refused too: a key or id written that way would slip past the hidden
        /// list, mutes and deletions.
        static func isGenuine(_ event: NostrEvent) -> Bool {
            BiteRules.isHex64(event.id) && BiteRules.isHex64(event.pubkey) && event.hasValidSignature()
        }
    }
}
