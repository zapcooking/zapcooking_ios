import Foundation
import Observation

/// Deletes a Bite: one request, signed by its creator, that also names their other posts of the
/// same video. The rules are "Deleting" in the website's `docs/bites-contract.md`.
///
/// Nothing goes through a queue: a request that's still waiting hasn't deleted anything.
struct BiteDeletion {
    /// Everything that goes.
    nonisolated struct Doomed: Sendable {
        /// Every version of the clip, and of its creator's other posts of the same video.
        var events: [NostrEvent]
        /// How many other posts that is.
        var others = 0
    }

    enum Outcome {
        /// `everywhere`: all of `confirm` have the request.
        case deleted(NostrEvent, everywhere: Bool)
        /// Try again with this one, so it's the same event.
        case unconfirmed(NostrEvent)
        case notSigned
        /// Someone else is signed in by now.
        case stopped
    }

    /// The relays Bites are published to. The clip is deleted when one of these has the request.
    nonisolated static let confirm = ["wss://nos.lol", "wss://relay.nostr.net", "wss://relay.primal.net"]
    /// Relays refuse events dated much further ahead than this.
    private nonisolated static let maxAhead = 5 * 60
    private nonisolated static let mostPosts = 200
    /// Anyone can put relays in a link, so only this many are used.
    private nonisolated static let mostOtherRelays = 3

    var ask: BiteAsk = PoolBiteRelays(retry: true).ask
    /// Whether the relay took it.
    var send: @Sendable (NostrEvent, String) async -> Bool = { await !RelayPool.publish(event: $0, to: [$1], timeout: 10).isEmpty }
    var sign: (_ by: Keypair, _ tags: [[String]], _ date: Int) async throws -> NostrEvent = {
        try await Signer.sign(keypair: $0, kind: Nip09.kindDeletion, tags: $1, content: "", createdAt: $2)
    }
    /// Who is signed in.
    var account: () -> String? = { NostrKey.load()?.pubkey }
    var now: () -> Int = { NostrClock.now() }
    /// How long a clip's own page waits for the other relays once one has answered, and for all of them.
    var grace: TimeInterval = 1.5
    var wait: TimeInterval = 4

    /// Every relay Bites reads, and up to three others the clip was seen on or its link names.
    nonisolated static func relays(seenOn: [String]) -> [String] {
        let ours = BitesFeed.sources.map(\.url)
        var others: [String] = []
        for url in seenOn.compactMap(RelayUrlValidator.canonicalize) where !ours.contains(url) && !others.contains(url) { others.append(url) }
        return ours + others.prefix(mostOtherRelays)
    }

    /// Whether its creator deleted this clip. `show` is called when it's time to show it anyway:
    /// a relay may be slow, or never answer.
    func isDeleted(_ clip: NostrEvent, seenOn: [String], show: @escaping @MainActor () -> Void) async -> Bool {
        var filters = [NostrFilter(kinds: [Nip09.kindDeletion], authors: [clip.pubkey], eTags: [clip.id])]
        if clip.kind == BiteRules.kind {
            filters.append(NostrFilter(kinds: [Nip09.kindDeletion], authors: [clip.pubkey], aTags: [BiteRules.clipKey(clip)]))
        }
        func timer(_ seconds: TimeInterval) -> Task<Void, Never> {
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(seconds))
                if !Task.isCancelled { show() }
            }
        }
        var timers = [timer(wait)]
        defer { timers.forEach { $0.cancel() } }
        let (ask, asked) = (ask, filters)
        return await withTaskGroup(of: (deleted: Bool, finished: Bool).self) { group in
            for url in Self.relays(seenOn: seenOn) {
                group.addTask {
                    let answer = await ask(url, asked, 8)
                    return (answer.events.contains { BiteRules.isDeleted(clip, by: $0) }, answer.finished)
                }
            }
            for await answer in group {
                if answer.deleted {
                    group.cancelAll()
                    return true
                }
                if answer.finished, timers.count == 1 { timers.append(timer(grace)) }
            }
            return false
        }
    }

    /// The clip with its creator's other posts of the same video, one of which would otherwise
    /// take its place. Looks for 4 seconds at most, and leaves out what wasn't found by then.
    func doomed(with clip: NostrEvent, seenOn: [String]) async -> Doomed {
        var filters = [NostrFilter(kinds: BiteRules.clipKinds, authors: [clip.pubkey], limit: Self.mostPosts)]
        if clip.kind == BiteRules.kind {
            filters.append(NostrFilter(kinds: [clip.kind], authors: [clip.pubkey], dTags: [BiteRules.dTag(of: clip)]))
        }
        let (ask, asked) = (ask, filters)
        let found = await withTaskGroup(of: [NostrEvent].self) { group in
            for url in Self.relays(seenOn: seenOn) { group.addTask { await ask(url, asked, 4).events } }
            return await group.reduce(into: []) { $0 += $1 }
        }
        return await Task.detached { Self.doomed(with: clip, among: found) }.value
    }

    nonisolated static func doomed(with clip: NostrEvent, among found: [NostrEvent]) -> Doomed {
        var held = [clip.id: clip]
        for event in found where event.pubkey == clip.pubkey && BiteRules.clipKinds.contains(event.kind) { held[event.id] = event }
        let key = BiteRules.clipKey(clip)
        let versions = held.values.filter { BiteRules.clipKey($0) == key }
        let keys = Set(held.values.filter { event in versions.contains { BiteRules.isSameVideo($0, event) } }.map(BiteRules.clipKey))
            .union([key])
        return Doomed(
            events: held.values.filter { keys.contains(BiteRules.clipKey($0)) }.sorted(by: BiteRules.isNewer), others: keys.count - 1
        )
    }

    /// `signed`: the request from an earlier try.
    func delete(_ doomed: Doomed, by keypair: Keypair, seenOn: [String], signed: NostrEvent? = nil) async -> Outcome {
        let owner = keypair.pubkey
        guard account() == owner else { return .stopped }
        var request = signed
        if request == nil {
            guard !doomed.events.isEmpty, doomed.events.allSatisfy({ $0.pubkey == owner }) else { return .notSigned }
            request = try? await sign(keypair, Self.tags(doomed.events), Self.date(doomed.events, now: now()))
            // A signer app can take a minute.
            guard account() == owner else { return .stopped }
        }
        guard let request else { return .notSigned }

        let (ask, send) = (ask, send)
        // These hear of it too, but don't decide.
        for url in Self.relays(seenOn: seenOn) where !Self.confirm.contains(url) { Task { _ = await send(request, url) } }
        var took = await Self.count { await send(request, $0) }
        if took == 0 {
            // One may have taken it without our hearing back.
            took = await Self.count { url in
                await ask(url, [NostrFilter(ids: [request.id])], 5).events.contains { $0.id == request.id }
            }
        }
        return took == 0 ? .unconfirmed(request) : .deleted(request, everywhere: took == Self.confirm.count)
    }

    nonisolated static func count(_ has: @escaping @Sendable (String) async -> Bool) async -> Int {
        await withTaskGroup(of: Bool.self) { group in
            for url in confirm { group.addTask { await has(url) } }
            return await group.reduce(into: 0) { $0 += $1 ? 1 : 0 }
        }
    }

    nonisolated static func tags(_ events: [NostrEvent]) -> [[String]] {
        func once(_ values: [String]) -> [String] {
            var seen = Set<String>()
            return values.filter { seen.insert($0).inserted }
        }
        return once(events.filter { $0.kind == BiteRules.kind }.map(BiteRules.clipKey)).map { ["a", $0] }
            + events.map { ["e", $0.id] }
            + once(events.map { String($0.kind) }).map { ["k", $0] }
    }

    /// An `a` tag only covers versions up to the request's own date. One dated too far ahead for
    /// that is covered by its `e` tag.
    nonisolated static func date(_ events: [NostrEvent], now: Int) -> Int {
        events.map(\.createdAt).filter { $0 <= now + maxAhead }.reduce(now, max)
    }
}

/// The "Delete this Bite?" sheet. It stays open until a relay has confirmed.
@Observable
@MainActor
final class BiteDelete {
    /// One for the app, so the sheet outlives the card it was opened from.
    static let shared = BiteDelete()

    enum Step { case looking, ready, deleting, notSigned, unconfirmed, partly }

    private(set) var isOpen = false
    private(set) var step = Step.looking
    /// Other posts of the same video that go too.
    private(set) var others = 0

    @ObservationIgnored private let deletion: BiteDeletion
    /// Gets the request, once a relay has it.
    @ObservationIgnored private let record: @MainActor (NostrEvent) async -> Void
    /// Every relay we publish to has confirmed.
    @ObservationIgnored private let celebrate: @MainActor () -> Void
    @ObservationIgnored private var keypair: Keypair?
    @ObservationIgnored private var seenOn: [String] = []
    @ObservationIgnored private var doomed: BiteDeletion.Doomed?
    @ObservationIgnored private var signed: NostrEvent?
    @ObservationIgnored private var looking: Task<Void, Never>?

    init(
        _ deletion: BiteDeletion? = nil,
        record: @escaping @MainActor (NostrEvent) async -> Void = {
            BiteTrail.shared.add($0)
            BitePosting.shared.deleted($0)
            await DeletionSender.record($0)
        },
        celebrate: @escaping @MainActor () -> Void = { SuccessToast.shared.show(BitesText.deleted) }
    ) {
        self.deletion = deletion ?? BiteDeletion()
        self.record = record
        self.celebrate = celebrate
    }

    /// Only for the creator of a clip, with an account that can sign.
    static func isOffered(_ clip: NostrEvent, to keypair: Keypair) -> Bool {
        clip.pubkey == keypair.pubkey && Signer.canSign(keypair)
    }

    /// `seenOn`: relays that may have it, besides the ones Bites reads.
    func open(_ clip: NostrEvent, seenOn: [String], by keypair: Keypair) {
        guard !isOpen, Self.isOffered(clip, to: keypair) else { return }
        self.keypair = keypair
        self.seenOn = seenOn
        doomed = nil
        signed = nil
        others = 0
        step = .looking
        isOpen = true
        looking = Task { [weak self, deletion] in
            let found = await deletion.doomed(with: clip, seenOn: seenOn)
            guard !Task.isCancelled, let self else { return }
            doomed = found
            others = found.others
            step = .ready
        }
    }

    /// Does nothing while the request is being sent.
    func close() {
        guard step != .deleting else { return }
        looking?.cancel()
        isOpen = false
    }

    func confirm() {
        guard isOpen, let doomed, let keypair, [.ready, .notSigned, .unconfirmed].contains(step) else { return }
        step = .deleting
        // Also when the screen is gone by then: the request may be on its way.
        Task {
            switch await deletion.delete(doomed, by: keypair, seenOn: seenOn, signed: signed) {
            case .deleted(let request, let everywhere):
                await record(request)
                if everywhere {
                    isOpen = false
                    celebrate()
                } else {
                    step = .partly
                }
            case .unconfirmed(let request):
                signed = request
                step = .unconfirmed
            case .notSigned: step = .notSigned
            case .stopped: isOpen = false
            }
        }
    }
}
