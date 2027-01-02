import Foundation
import Observation

/// View model for the Trending screen. Wraps `feeds.nostrarchives.com`'s pre-ranked
/// relay feeds: in `.notes` mode each (metric, timeframe) combo maps to a distinct
/// relay URL that returns a finite ranked snapshot; in `.users` mode the upandcoming
/// relay returns kind-0 events for the trending profile list.
///
/// We use one-shot `RelayPool.query` rather than a persistent subscription — the
/// upstream relay sends a snapshot then EOSEs, so polling on user input matches the
/// Android client's "resubscribe on metric change" behaviour.
@Observable
@MainActor
final class TrendingFeedViewModel {
    let keypair: Keypair

    var mode: TrendingMode = .notes
    var metric: TrendingMetric = .reactions
    var timeframe: TrendingTimeframe = .today

    var events: [NostrEvent] = []
    var users: [ProfileData] = []
    var profiles: [String: ProfileData] = [:]
    var isLoading: Bool = false
    var lastError: String?

    @ObservationIgnored private var hideObserved = false
    @ObservationIgnored private var hideObserver: NSObjectProtocol?
    @ObservationIgnored private var deletedPosts: DeletedPosts?
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    @ObservationIgnored private var profileUpdatesTask: Task<Void, Never>?
    @ObservationIgnored private var sweepSourceId: UUID?
    @ObservationIgnored private let profileRepo = ProfileRepository.shared

    @ObservationIgnored private let query: AskRelays

    init(
        keypair: Keypair,
        query: @escaping AskRelays = { await RelayPool.query(relays: $0, filter: $1, timeout: $2) }
    ) {
        self.keypair = keypair
        self.query = query
    }

    deinit {
        profileUpdatesTask?.cancel()
        if let hideObserver { NotificationCenter.default.removeObserver(hideObserver) }
        if let id = sweepSourceId {
            // Capture before crossing the actor boundary so we don't touch
            // `self` after deinit.
            Task { @MainActor in MissingProfileWatcher.shared.unregisterSource(id) }
        }
    }

    private func ensureProfileUpdatesSubscription() {
        if profileUpdatesTask != nil { return }
        profileUpdatesTask = Task { @MainActor [weak self] in
            for await pk in MissingProfileWatcher.shared.updates {
                guard let self else { return }
                if let p = self.profileRepo.get(pk) { self.profiles[pk] = p }
            }
        }
        if sweepSourceId == nil {
            sweepSourceId = MissingProfileWatcher.shared.registerSource { [weak self] in
                self?.events ?? []
            }
        }
    }

    var displayTitle: String {
        switch mode {
        case .notes:
            return "Trending \(metric.label) · \(timeframe.label)"
        case .users:
            return "Up & Coming"
        }
    }

    func start() async {
        ensureProfileUpdatesSubscription()
        observeContentHidden()
        deletedPosts = DeletedPosts { [weak self] isDeleted in self?.events.removeAll(where: isDeleted) }
        guard events.isEmpty && users.isEmpty else { return }
        await load()
    }

    private func observeContentHidden() {
        guard !hideObserved else { return }
        hideObserved = true
        hideObserver = NotificationCenter.default.addObserver(
            forName: .contentHidden, object: nil, queue: .main
        ) { [weak self] note in
            let eventIds = Set(note.userInfo?[ContentHideKey.eventIds] as? [String] ?? [])
            let pubkeys = Set(note.userInfo?[ContentHideKey.pubkeys] as? [String] ?? [])
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.events = self.events.removingHidden(eventIds: eventIds, pubkeys: pubkeys)
                if !pubkeys.isEmpty {
                    self.users.removeAll { pubkeys.contains($0.pubkey) }
                }
            }
        }
    }

    func refresh() async {
        EngagementRepository.shared.requestFullResync()
        await load()
    }

    func setMode(_ newMode: TrendingMode) {
        guard mode != newMode else { return }
        mode = newMode
        events = []
        users = []
        Task { await load() }
    }

    func setMetric(_ newMetric: TrendingMetric) {
        let modeChanged = mode != .notes
        if modeChanged { mode = .notes }
        if !modeChanged && metric == newMetric { return }
        metric = newMetric
        events = []
        users = []
        Task { await load() }
    }

    func setTimeframe(_ newTimeframe: TrendingTimeframe) {
        guard timeframe != newTimeframe else { return }
        timeframe = newTimeframe
        if mode == .notes {
            events = []
            Task { await load() }
        }
    }

    // MARK: - Loading

    private func load() async {
        loadTask?.cancel()
        let task = Task { [mode, metric, timeframe] in
            await performLoad(mode: mode, metric: metric, timeframe: timeframe)
        }
        loadTask = task
        await task.value
    }

    private func performLoad(
        mode: TrendingMode,
        metric: TrendingMetric,
        timeframe: TrendingTimeframe
    ) async {
        isLoading = true
        lastError = nil
        defer { isLoading = false }

        switch mode {
        case .notes:
            await loadNotes(metric: metric, timeframe: timeframe)
        case .users:
            await loadUsers()
        }
    }

    private func loadNotes(metric: TrendingMetric, timeframe: TrendingTimeframe) async {
        let url = TrendingRelay.notesURL(metric: metric, timeframe: timeframe)
        let filter = NostrFilter(
            kinds: FeedViewModel.relayFeedKinds,
            limit: 100
        )

        let results = await query([url], filter, 12)
        guard !Task.isCancelled else { return }
        // Bail out if the user changed mode/metric/timeframe while the query was in flight.
        guard self.mode == .notes, self.metric == metric, self.timeframe == timeframe else { return }

        // Preserve the relay's delivery order (which encodes the ranking) — do not
        // re-sort by createdAt the way the follow feed does.
        var seen = Set<String>()
        let ordered = results.filter { seen.insert($0.id).inserted && !DeletedPosts.wasDeleted($0) }
        events = ordered

        if results.isEmpty {
            lastError = "No results from \(URL(string: url)?.host ?? url)"
        }

        // Persist anything ObjectBox cares about (kinds 1/6/20 etc — see EventStore.persistedKinds).
        if !results.isEmpty {
            let toPersist = results
            Task { await EventPersistQueue.shared.enqueue(toPersist) }
        }

        MissingProfileWatcher.shared.observe(events)
    }

    private func loadUsers() async {
        let url = TrendingRelay.usersURL
        let filter = NostrFilter(kinds: [0], limit: 100)

        let results = await RelayPool.query(
            relays: [url],
            filter: filter,
            timeout: 12
        )
        guard !Task.isCancelled else { return }
        guard self.mode == .users else { return }

        var seenPubkeys = Set<String>()
        var collected: [ProfileData] = []
        for event in SearchViewModel.verifiedKind0Results(results) {
            if !seenPubkeys.insert(event.pubkey).inserted { continue }
            if let profile = profileRepo.updateFromEvent(event) {
                collected.append(profile)
                profiles[profile.pubkey] = profile
            }
        }
        users = collected

        if collected.isEmpty {
            lastError = "No trending users right now"
        }
    }

}
