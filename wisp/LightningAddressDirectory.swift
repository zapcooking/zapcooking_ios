import Foundation

/// Knows which `name@domain.tld` handles in note text can actually be paid.
///
/// An email address, a NIP-05 handle and a Lightning address are spelled the
/// same way, so the text alone can't tell them apart. The only real test is
/// the address's own LNURL-pay endpoint. Until that has answered with a pay
/// request, the handle stays plain text (see `RichContentView`).
///
/// Answers are kept in memory for the session, and concurrent questions about
/// one address share a single request.
@MainActor
final class LightningAddressDirectory {
    static let shared = LightningAddressDirectory()

    enum Verdict: Equatable, Sendable {
        case payable
        /// The domain answered, and it isn't a Lightning address.
        case notPayable
        /// No usable answer (offline, timeout, server error). Says nothing
        /// about the address, so it is asked again soon.
        case unknown

        /// How long the answer stands before the address is asked again.
        var lifetime: TimeInterval {
            switch self {
            case .payable:    return 24 * 3600
            case .notPayable: return 3600
            case .unknown:    return 60
            }
        }
    }

    /// Lookups one note may cause. Handles past this stay plain text, so a
    /// note stuffed with addresses can't fan out into dozens of requests.
    static let maxLookupsPerNote = 5

    private struct Entry {
        let verdict: Verdict
        let expires: Date
    }

    private let lookup: @Sendable (String) async -> Verdict
    private let now: () -> Date
    private let cacheLimit = 500
    private var cache: [String: Entry] = [:]
    private var inFlight: [String: Task<Verdict, Never>] = [:]

    init(
        lookup: @escaping @Sendable (String) async -> Verdict = { await LnurlResolver.payability(of: $0) },
        now: @escaping () -> Date = { Date() }
    ) {
        self.lookup = lookup
        self.now = now
    }

    /// The answer already in hand, if it still stands. Never touches the network.
    func cached(_ address: String) -> Verdict? {
        guard let entry = cache[address.lowercased()], entry.expires > now() else { return nil }
        return entry.verdict
    }

    /// The answer for `address`, asking its domain when none is in hand.
    func verdict(for address: String) async -> Verdict {
        let key = address.lowercased()
        if let known = cached(key) { return known }
        if let running = inFlight[key] { return await running.value }

        let lookup = self.lookup
        let task = Task { await lookup(key) }
        inFlight[key] = task
        let verdict = await task.value
        inFlight[key] = nil
        store(verdict, for: key)
        return verdict
    }

    func store(_ verdict: Verdict, for address: String) {
        if cache.count >= cacheLimit {
            let date = now()
            cache = cache.filter { $0.value.expires > date }
            if cache.count >= cacheLimit, let key = cache.keys.first { cache.removeValue(forKey: key) }
        }
        cache[address.lowercased()] = Entry(verdict: verdict, expires: now().addingTimeInterval(verdict.lifetime))
    }
}
