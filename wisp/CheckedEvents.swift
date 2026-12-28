import Foundation

/// Picks the event to use from what relays sent: the newest one with the right kind, author
/// and signature.
nonisolated enum CheckedEvents {
    /// The newest event of this kind that `author` signed.
    static func newest(_ events: [NostrEvent], kind: Int, by author: String) -> NostrEvent? {
        newestValid(events.filter { $0.kind == kind && $0.pubkey == author })
    }

    /// The same for each author.
    static func newestByAuthor(_ events: [NostrEvent], kind: Int) -> [String: NostrEvent] {
        Dictionary(grouping: events.filter { $0.kind == kind }, by: \.pubkey).compactMapValues(newestValid)
    }

    private static func newestValid(_ events: [NostrEvent]) -> NostrEvent? {
        events.sorted { PlannerLogic.isNewer($0, than: $1) }.first { $0.hasValidSignature() }
    }

    /// The date for a new version of something dated `saved`: always later. Nil when there is no
    /// later date, and then it can't be replaced.
    static func date(after saved: Int, now: Int = NostrClock.now()) -> Int? {
        saved == .max ? nil : max(now, saved + 1)
    }
}

extension NostrEvent {
    /// Changes when any field does. For comparing copies while the app runs; it can't be predicted
    /// from outside, and isn't the same after a restart.
    nonisolated var fingerprint: Int {
        var hasher = Hasher()
        hasher.combine(id)
        hasher.combine(sig)
        hasher.combine(pubkey)
        hasher.combine(kind)
        hasher.combine(createdAt)
        hasher.combine(tags)
        hasher.combine(content)
        return hasher.finalize()
    }
}

/// Drops the copies of an event that other relays send too. A copy that isn't the same is
/// checked, and passed on once if it's genuine.
nonisolated struct EventCopies {
    enum Answer {
        case first
        /// Genuine, and not the same as the first one.
        case genuine
        case drop
    }

    /// How many copies that aren't genuine are checked for one relay.
    static let badCopies = 20

    private var seen: [String: (fingerprint: Int, settled: Bool)] = [:]
    private var bad: [String: Int] = [:]

    mutating func add(_ event: NostrEvent, from relay: String) -> Answer {
        let fingerprint = event.fingerprint
        guard let known = seen[event.id] else {
            seen[event.id] = (fingerprint, false)
            return .first
        }
        guard !known.settled, known.fingerprint != fingerprint, bad[relay, default: 0] < Self.badCopies else { return .drop }
        guard event.hasValidSignature() else {
            bad[relay, default: 0] += 1
            return .drop
        }
        seen[event.id] = (fingerprint, true)
        return .genuine
    }
}

/// Remembers which of an account's saved records came from a checked event, or were signed here
/// from one. The date of any other saved record counts as unknown (0) until a checked event has
/// been read.
nonisolated enum CheckedMark {
    static func key(_ kind: Int, _ pubkey: String) -> String { "checked_\(kind)_\(pubkey)" }

    /// `saved` when the record with that date is a checked one, or else 0.
    static func date(_ kind: Int, _ pubkey: String, saved: Int) -> Int {
        saved > 0 && UserDefaults.standard.integer(forKey: key(kind, pubkey)) == saved ? saved : 0
    }

    /// Whether a quick read may replace the record saved with this date. It can bring an old
    /// version. While the saved one isn't checked, only `OwnEventReader` decides that an
    /// older one is right.
    static func quickReadMayUse(_ event: NostrEvent, saved: Int) -> Bool {
        date(event.kind, event.pubkey, saved: saved) > 0 || event.createdAt >= saved
    }

    static func set(_ kind: Int, _ pubkey: String, date: Int) {
        if date > 0 {
            UserDefaults.standard.set(date, forKey: key(kind, pubkey))
        } else {
            UserDefaults.standard.removeObject(forKey: key(kind, pubkey))
        }
    }

    /// Keeps one copy of an unchecked record that is about to be replaced. Nothing reads it.
    static func keepOld(_ savedKey: String) {
        let defaults = UserDefaults.standard
        guard let old = defaults.object(forKey: savedKey), defaults.object(forKey: oldKey(savedKey)) == nil else { return }
        defaults.set(old, forKey: oldKey(savedKey))
    }

    static func oldKey(_ savedKey: String) -> String { "before_check_" + savedKey }
}

/// Reads the newest version of one of the account's own records when the app doesn't hold a checked
/// one: at the start, and before an edit. Tells "there is none" from "couldn't find out".
struct OwnEventReader {
    enum Result {
        case found(NostrEvent)
        /// Enough of the built-in relays answered, nobody has one, and nobody sent a bad one.
        case none
        case failed
    }

    var reader = RelayReader()
    /// Decide whether the answer is certain. Only built-in ones.
    var counted: [String] = PlannerRelays.clean(RelayDefaults.indexers + RelayDefaults.defaults)
    /// Asked too, and what they send counts, but not their "nothing".
    var extra: (_ pubkey: String) -> [String] = {
        PlannerRelays.clean(
            (RelayListRepository.shared.cachedStrictWriteRelays($0) ?? []) + RelaySettingsRepository.shared.publishTargets(pubkey: $0)
        )
    }
    var limit: TimeInterval = 12
    /// How many versions to ask each relay for.
    static let versions = 5

    func read(_ kind: Int, _ pubkey: String) async -> Result {
        await read([kind], pubkey)[kind] ?? .failed
    }

    /// `saved`: the dates of the unchecked records here, for the read at the start. If a relay didn't
    /// answer, it may have the saved version. So an older one is no answer then, unless the saved
    /// date can't be right.
    func read(_ kinds: [Int], _ pubkey: String, saved: [Int: Int] = [:]) async -> [Int: Result] {
        let reads = await reader.read(
            kinds, prefix: "own-record",
            filters: kinds.map { NostrFilter(kinds: [$0], authors: [pubkey], limit: Self.versions) },
            relays: PlannerRelays(own: counted, extra: extra(pubkey).filter { !counted.contains($0) }),
            limit: limit,
            item: { kinds.contains($0.kind) && $0.pubkey == pubkey ? $0.kind : nil }
        )
        return Dictionary(uniqueKeysWithValues: reads.map { kind, read in
            let result = Self.result(read)
            if case .found(let event) = result, let date = saved[kind], event.createdAt < date,
               date <= NostrClock.now() + Self.clockError, !read.unfinished.isEmpty { return (kind, .failed) }
            return (kind, result)
        })
    }

    /// How far ahead another device's clock may be.
    private static let clockError = 600

    private static func result(_ read: RelayItemRead) -> Result {
        guard read.complete else { return .failed }
        // `RelayReader` has checked the signatures.
        let newest = read.events.reduce(nil as NostrEvent?) { PlannerLogic.isNewer($1, than: $0) ? $1 : $0 }
        return newest.map { .found($0) } ?? (read.sentBad ? .failed : .none)
    }
}
