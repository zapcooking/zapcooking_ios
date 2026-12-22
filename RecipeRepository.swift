import Foundation
import Observation

/// The recipe read path — the one place recipes are fetched, deduped and
/// cached. Feed, detail, and tag-feed surfaces consume this; none of
/// them should query relays or dedupe on its own.
///
/// Contract (`ZAPCOOKING_IOS_BUILD.md` §Phase 1 / 1.2):
/// - `{kinds:[30023], #t:[zapcooking, nostrcooking]}` fanned out to the
///   **articles union** (`RelayDefaults.articles`) — not the general article
///   path, which routes to the wrong relays, and not `indexers`, which is the
///   kind-0/3/10002 discovery pool.
/// - Deduped by addressable coordinate `kind:author:dTag`, newest `created_at`
///   wins, **lower event id wins on a tie** (NIP-01).
/// - `requestRecipe(author:dTag:)` resolves cache-first, then through the same
///   union with the same dedup — one code path.
/// - `HiddenRecipes` (exact coordinates + d-tag prefixes) is applied inside
///   ``deduped(_:)`` / ``requestRecipe(author:dTag:)`` / ``cached(author:dTag:)``
///   so feed, tag feed, detail, and search inherit one hide. Do not
///   re-filter in views.
/// - The **feed** paints from ObjectBox before any relay is contacted
///   (Concern 1.5 / §4.1). An empty union does not wipe that paint — the
///   grid is cache ∪ live and never shrinks below the cached set.
/// - The **tag feed** (Concern 1.7) is a separate session: same union,
///   `tagFeedFilter`, same mute-only / newest-wins rules, own submit path
///   so opening a category does not cancel the mounted Recipes tab.
///
/// **The dedup is not implemented here.** `dedupeAcrossFormats` (Concern 2.2)
/// already is this contract: its comparator is `rank desc, created_at desc,
/// id asc`, and with `RecipeFormats.active == [Nip23RecipeFormat()]` every
/// surviving event is kind 30023 and every rank is 0 — so its
/// `RecipeKey(author, slug)` is exactly `30023:author:dTag` and the comparator
/// collapses to `created_at desc, id asc`. Writing a second one here is the
/// drift this concern exists to prevent, and the second one would be the
/// untested one.
///
/// Filters and relay routing likewise come from the format seam
/// (`RecipeFormats.primary`), so the kind, the `#t` values and the paging
/// window have one definition.
///
/// §7 lessons that shaped this file:
/// - **§7.3** — filtering is **mute-only**. No spam scorer runs in this path;
///   Android's over-filtered legitimate food posts and an exception inside the
///   collector could cancel the whole stream.
/// - **§7.4** — load / refresh / pagination are serialized through one submit
///   path that cancels the previous job before issuing the next REQ, because
///   search relays rate-limit per connection (99 events, then 0 twelve seconds
///   later on an identical filter).
/// - **§7.2 / §7.5** — subscription identity and teardown are `RelayPool`'s
///   job and it already satisfies both: `queryDetailed` mints
///   `"q-" + UUID().prefix(8)` (process-wide unique — Kotlin's `AtomicInteger`
///   is that lesson's *mechanism*, not its requirement) and `deregister`
///   closes only the subIds it opened, on the relays it opened them on.
///   Nothing here re-implements either.
/// - **§7.7** — union coverage is uneven and a relay returning nothing is
///   normal, so queries wait for the whole union rather than the first
///   answer, and no relay's silence fails the query.
@Observable
@MainActor
final class RecipeRepository {

    /// Deduped recipe events, newest first. The feed renders this directly.
    private(set) var recipes: [NostrEvent] = [] {
        didSet { recipesVersion += 1 }
    }

    /// Bumped whenever ``recipes`` is set, so the Recipes tab can tell whether
    /// the order it worked out is still current without comparing the lists.
    /// Observed: when the order is current, this is all the tab reads.
    private(set) var recipesVersion = 0

    /// How a load-more page ended. Some relays may not have answered.
    enum PageEnd {
        /// Older events came back. They may all be recipes we had.
        case moved
        case nothingOlder
        /// No relay answered.
        case failed
    }

    /// How many load-more pages have finished (a cancelled one hasn't), and how
    /// the last one ended.
    @ObservationIgnored private(set) var finishedPages = 0
    @ObservationIgnored private(set) var lastPageEnd = PageEnd.moved

    private(set) var isLoading = false

    /// The newest page is in, and the gap between it and older recipes is being
    /// fetched. What it finds is added in one go at the end.
    private(set) var isFilling = false

    /// How many fills have added recipes.
    @ObservationIgnored private(set) var fills = 0

    /// How many extra pages one load or refresh may fetch, and for how long.
    /// Whatever is left carries on next time.
    static let fillPageLimit = 8
    @ObservationIgnored private let fillTime: Duration

    /// What has been fetched. Opening a recipe, or painting stored ones, doesn't change it.
    @ObservationIgnored private var covered = RecipeFeedCoverage()
    /// A fill goes down to here: the oldest recipe stored at launch.
    @ObservationIgnored private var fillFloor: Int?
    /// Recipes a fill has found and not added yet.
    @ObservationIgnored private var found: [NostrEvent] = []
    /// A page couldn't be stored (a full disk), so ``covered`` mustn't be saved any more.
    @ObservationIgnored private var storeFailed = false
    /// The most relays that answered one page since launch.
    @ObservationIgnored private var mostAnswered = 0
    @ObservationIgnored private var painted = false
    @ObservationIgnored private(set) var filling: Task<Void, Never>?
    /// Where ``covered`` is saved. Nil in tests that don't need it.
    @ObservationIgnored private let coverageDefaults: UserDefaults?
    @ObservationIgnored private let now: () -> Int

    /// True once a load has completed, whatever the event count. A
    /// legitimately empty result must not look like "never loaded" or the feed
    /// re-queries and gets throttled (§7.4).
    private(set) var hasLoaded = false

    /// Independent category-feed state. Browsing `#italian` must not
    /// rewrite ``recipes`` — the Recipes tab stays mounted (§7.4 / 1.5).
    private(set) var tagRecipes: [NostrEvent] = []
    private(set) var isTagLoading = false
    private(set) var hasTagLoaded = false
    private(set) var tagExhausted = false

    /// The slug ``loadTagFeed(tag:limit:)`` last started, already normalized.
    /// Internal so tests can assert a blank tag is a no-op.
    @ObservationIgnored private(set) var activeTag: String?

    @ObservationIgnored private var tagByCoordinate: [String: NostrEvent] = [:]

    @ObservationIgnored private(set) var tagInFlight: Task<Void, Never>?
    @ObservationIgnored private var tagSubmitGeneration = 0

    /// Independent authored-session state (Concern 3.2 — the My Kitchen
    /// Published tab). Same union, `authorFeedFilter`, same dedup and
    /// HiddenRecipes reduction, own submit path so opening My Kitchen does
    /// not cancel the mounted Recipes tab. Port of Android
    /// `RecipeRepository.AuthoredSession`.
    private(set) var authoredRecipes: [NostrEvent] = []
    private(set) var isAuthoredLoading = false
    private(set) var hasAuthoredLoaded = false

    /// The pubkey ``loadAuthoredFeed(author:limit:)`` last started.
    @ObservationIgnored private(set) var activeAuthor: String?

    @ObservationIgnored private var authoredByCoordinate: [String: NostrEvent] = [:]

    @ObservationIgnored private(set) var authoredInFlight: Task<Void, Never>?
    @ObservationIgnored private var authoredSubmitGeneration = 0

    /// Live profile Recipes-tab sessions, keyed by author pubkey. Held
    /// **weakly**: a session belongs to the profile screen that asked for it
    /// (`ProfileViewModel` keeps the only strong reference) and is released
    /// when that screen goes away, so nothing here needs a cap. Kept at all
    /// so ``removeRecipe(coordinate:asOf:)`` and ``dropHidden()`` reach every
    /// profile on the navigation stack, not just My Kitchen.
    @ObservationIgnored private var profileSessions: [String: WeakAuthorSession] = [:]

    /// Open recipe packs. Some of their recipes are only on relays the recipe union
    /// leaves out, so ``requestRecipe(author:dTag:)`` looks here too. Held weakly,
    /// like ``profileSessions``.
    @ObservationIgnored private var packs: [WeakRecipeHolder] = []

    /// Coordinates the author deleted this session, mapped to the deleted
    /// event's `created_at` (Concern 3.2). Ingest drops any copy dated at or
    /// before that stamp, so a laggard relay that has not yet received the
    /// blanked replacement cannot resurrect the card mid-session — the
    /// in-memory analog of Android's `deletedEventsRepo.markDeletedAddress`.
    /// A strictly newer republish at the coordinate passes the filter and
    /// revives the address, same as Android.
    @ObservationIgnored private var deletedCoordinateStamps: [String: Int] = [:]

    /// Every recipe event seen this session, keyed by addressable coordinate.
    /// This is what makes `requestRecipe` cache-first for anything the feed has
    /// already pulled.
    @ObservationIgnored private var byCoordinate: [String: NostrEvent] = [:]

    /// §7.4: the single submit path's in-flight job. Cancelled before the next
    /// REQ is issued.
    ///
    /// Internal rather than private purely so tests can await the submit path
    /// deterministically. Production callers observe ``isLoading``; nothing in
    /// the app should await or cancel this directly.
    @ObservationIgnored private(set) var inFlight: Task<Void, Never>?

    /// Bumped by every submit, so a job can tell whether it is still the
    /// current one when it finishes. See ``submit(_:)``.
    @ObservationIgnored private var submitGeneration = 0

    /// The recipe read union. Coverage is deliberately uneven — a relay
    /// returning nothing is normal — and that is not a failure.
    @ObservationIgnored private let relays: [String]

    @ObservationIgnored private let format: any RecipeFormat

    /// The mute predicate, injected for the same reason `relays` and `format`
    /// are: `MuteRepository.shared` is a singleton whose state is `private(set)`
    /// and written through UserDefaults and a relay republish, so without this
    /// the divergence between what is *held* and what is *shown* — the thing
    /// ``oldestHeldCreatedAt`` exists to keep separate — has no test that can
    /// fail.
    @ObservationIgnored private let isMuted: @MainActor (String) -> Bool

    /// Reporter-local hide (NIP-56). Injected so tests can assert a reported
    /// coordinate leaves the feed without touching `ReportedContent.shared`.
    @ObservationIgnored private let isReported: @MainActor (NostrEvent) -> Bool

    /// ObjectBox seed. Production (`shared`) reads kind-30023; tests inject
    /// a fixture so they stay hermetic and do not touch ObjectBox.
    @ObservationIgnored private let seedCache: () async -> [NostrEvent]

    /// Persist network results so the next cold launch can paint. Tests
    /// inject a no-op; production writes to `EventStore`, not through
    /// `EventPersistQueue`, which doesn't say when it has written.
    /// Returns once they are stored, and throws if they couldn't be.
    @ObservationIgnored private let persist: ([NostrEvent]) async throws -> Void

    /// The main feed's relay query: nil when no relay answered. Tests inject pages.
    @ObservationIgnored private let fetchFeed: ((NostrFilter) async -> [NostrEvent]?)?
    /// How many of ``relays`` answered the last ``fetchFeed``.
    @ObservationIgnored private let fetchFeedAnswered: () -> Int

    static let shared = RecipeRepository(
        seedCache: { await EventStore.shared.seedRecipes() },
        persist: { events in
            guard !events.isEmpty else { return }
            let stored = await EventStore.shared.persist(events)
            MissingProfileWatcher.shared.observe(events)
            if !stored { throw CocoaError(.fileWriteUnknown) }
        },
        coverageDefaults: .standard
    )

    /// `format` / `isMuted` / `seedCache` / `persist` default in the body
    /// rather than as default arguments: default arguments are evaluated in
    /// the caller's context, and this module defaults to `MainActor`
    /// isolation, so naming an isolated static there is an error under Swift 6.
    ///
    /// The no-op seed / persist defaults keep `RecipeRepository(relays:)`
    /// hermetic for tests. Production goes through ``shared``.
    init(
        relays: [String] = RelayDefaults.articles,
        format: (any RecipeFormat)? = nil,
        isMuted: (@MainActor (String) -> Bool)? = nil,
        isReported: (@MainActor (NostrEvent) -> Bool)? = nil,
        seedCache: (() async -> [NostrEvent])? = nil,
        persist: (([NostrEvent]) async throws -> Void)? = nil,
        fetchFeed: ((NostrFilter) async -> [NostrEvent]?)? = nil,
        fetchFeedAnswered: @escaping () -> Int = { 0 },
        coverageDefaults: UserDefaults? = nil,
        fillTime: Duration = .seconds(20),
        now: (() -> Int)? = nil
    ) {
        self.relays = relays
        self.format = format ?? RecipeFormats.primary
        self.isMuted = isMuted ?? { MuteRepository.shared.isBlocked($0) }
        self.isReported = isReported ?? { ReportedContent.shared.isHidden($0) }
        self.seedCache = seedCache ?? { [] }
        self.persist = persist ?? { _ in }
        self.fetchFeed = fetchFeed
        self.fetchFeedAnswered = fetchFeedAnswered
        self.coverageDefaults = coverageDefaults
        self.fillTime = fillTime
        self.now = now ?? { Int(Date().timeIntervalSince1970) }
    }

    // MARK: - Coordinate

    /// The addressable coordinate `kind:author:dTag`.
    ///
    /// d-tags are stored **raw** — real ones contain `(`, `)` and `/`, and
    /// callers URL-encode at route boundaries. Sanitizing here would break the
    /// join with the events relays actually return.
    nonisolated static func coordinate(kind: Int, author: String, dTag: String) -> String {
        "\(kind):\(author):\(dTag)"
    }

    nonisolated static func coordinate(_ event: NostrEvent) -> String {
        coordinate(kind: event.kind, author: event.pubkey, dTag: RecipeParser.dTag(event))
    }

    // MARK: - The one shared reduction

    /// Drop non-recipes, dedupe by addressable coordinate, order newest first.
    ///
    /// Delegates the dedup to `dedupeAcrossFormats` — see the type doc for why
    /// that function *is* this concern's contract rather than merely resembling
    /// it. Two things are added on top, and neither duplicates it:
    ///
    /// - **Ordering.** `dedupeAcrossFormats` returns first-insertion order,
    ///   which is relay arrival order. A feed needs newest-first, and the sort
    ///   carries the same `created_at desc, id asc` tiebreaker so two launches
    ///   that received the same events in different orders render identically.
    /// - **HiddenRecipes.** Exact coordinates and d-tag prefixes (the 2.3
    ///   live-publish leftovers) drop here so feed, tag feed, detail, and
    ///   search inherit one hide. Muting is still applied separately; see
    ///   ``visible(_:)``.
    ///
    /// Note this also *filters*: `dedupeAcrossFormats` drops any event no
    /// active format claims, and `Nip23RecipeFormat.matches` is
    /// `RecipeParser.isRecipe`, which requires the recipe markdown template as
    /// well as the kind and `#t`. A plain article carrying `#t zapcooking` is
    /// dropped here rather than in the view.
    static func deduped(_ events: [NostrEvent]) -> [NostrEvent] {
        dedupeAcrossFormats(events.filter { !HiddenRecipes.isHidden($0) }) { RecipeFormats.rankOf($0) }
            .sorted { a, b in
                if a.createdAt != b.createdAt { return a.createdAt > b.createdAt }
                return a.id < b.id
            }
    }

    /// Mute-only visibility filter (§7.3). Separate from ``deduped(_:)`` so the
    /// dedup stays one path shared with `requestRecipe`, while the feed's
    /// visibility policy stays a policy — and so a direct recipe link is not
    /// silently resolved to nil by a mute.
    func visible(_ events: [NostrEvent]) -> [NostrEvent] {
        events.filter { !isMuted($0.pubkey) && !isReported($0) }
    }

    /// Re-apply ``visible(_:)`` to whatever is held. Called after a successful
    /// report so the Recipes tab and tag feeds drop the card immediately.
    func dropHidden() {
        recipes = visible(Self.deduped(Array(byCoordinate.values)))
        tagRecipes = visible(Self.deduped(Array(tagByCoordinate.values)))
        authoredRecipes = visible(Self.deduped(Array(authoredByCoordinate.values)))
        for session in liveProfileSessions {
            session.recipes = visible(Self.deduped(Array(session.byCoordinate.values)))
        }
    }

    // MARK: - Feed

    /// First load. Paints ObjectBox **before** the union is contacted, then
    /// merges the live window into the same coordinate map. No-op once loaded
    /// or while a job is already running — use ``refresh()`` to re-query,
    /// which is the only re-query path (§7.4).
    ///
    /// The `isLoading` half of the guard is load-bearing, not defensive: SwiftUI
    /// re-runs `.task` / `.onAppear` on state changes, and without it each
    /// re-run would cancel the in-flight job and issue an **identical filter on
    /// the same connection** — precisely the sequence that returned 99 events
    /// and then 0 twelve seconds later on Android.
    ///
    /// `reset` is false: a silent union (airplane mode, one empty relay) must
    /// not wipe the cache-seeded paint. The grid is cache ∪ live.
    func load(limit: Int = 100) {
        guard !hasLoaded, !isLoading else { return }
        loadNewest(limit)
    }

    /// Merge persisted recipes into ``recipes`` without marking the feed
    /// loaded and without opening a socket. Called as the first step of
    /// ``load(limit:)`` so the first paint is local.
    func paintFromCache() async {
        let cached = await seedCache()
        guard !Task.isCancelled else { return }
        painted = true
        // Plain articles are stored under the same kind.
        let oldest = Self.deduped(cached).last?.createdAt
        covered = .load(from: coverageDefaults, oldestStored: oldest, now: now())
        fillFloor = oldest.map { RecipeFeedCoverage.floor(in: coverageDefaults, oldestStored: $0) }
        if !cached.isEmpty { ingest(cached, reset: false) }
    }

    /// Pull-to-refresh: the one deliberate re-query. Merges — does not
    /// clear — so an empty union cannot blank a painted cache.
    func refresh(limit: Int = 100) {
        loadNewest(limit)
    }

    /// The newest page, then a fill if it doesn't reach what we already have.
    private func loadNewest(_ limit: Int) {
        submit {
            if !self.painted { await self.paintFromCache() }
            let end = await self.fetchPage(until: nil, limit: limit)
            if !Task.isCancelled, end == .moved { self.fill(limit) }
        }
    }

    /// Fetch what is missing between the newest page and the oldest stored recipe,
    /// newest first. A gap left by an earlier fill is still in ``covered``, so it is
    /// filled too.
    private func fill(_ limit: Int) {
        guard !covered.isComplete(downTo: fillFloor) else { return finishFill(complete: true) }
        isFilling = true
        filling = Task { @MainActor in
            let clock = ContinuousClock()
            let stop = clock.now.advanced(by: self.fillTime)
            var pages = 0
            var end = PageEnd.moved
            while !self.covered.isComplete(downTo: self.fillFloor), end == .moved,
                  pages < Self.fillPageLimit, clock.now < stop {
                end = await self.fetchPage(until: self.covered.reached, limit: limit, filling: true)
                guard !Task.isCancelled else { return }
                pages += 1
            }
            self.finishFill(complete: end == .nothingOlder || self.covered.isComplete(downTo: self.fillFloor))
            self.isFilling = false
        }
    }

    private func saveCoverage() {
        if !storeFailed { covered.save(to: coverageDefaults) }
    }

    private func finishFill(complete: Bool) {
        if complete {
            covered.completed(at: now())
            saveCoverage()
        }
        guard !found.isEmpty else { return }
        fills += 1
        ingest([])
    }

    /// Page backwards in time from ``pageCursor``. Scroll fires this
    /// repeatedly, so it yields to a job already in flight for the same reason
    /// ``load(limit:)`` does.
    func loadMore(limit: Int = 100) {
        guard !isLoading, !isFilling, let cursor = pageCursor else { return }
        submit {
            let end = await self.fetchPage(until: cursor, limit: limit)
            guard !Task.isCancelled else { return }
            self.lastPageEnd = end
            self.finishedPages += 1
        }
    }

    /// Where the next page starts: the bottom of what has been fetched without a
    /// gap. Not the oldest recipe held, which may be one opened from a link. That is
    /// only used when no page has ever come back.
    var pageCursor: Int? { covered.reached ?? oldestHeldCreatedAt }

    /// Every stored recipe has been deleted (logout).
    func forgetCoverage() {
        inFlight?.cancel()
        filling?.cancel()
        submitGeneration += 1
        isLoading = false
        isFilling = false
        covered = RecipeFeedCoverage()
        fillFloor = nil
        found = []
    }

    /// The oldest event **held**, not the oldest *shown*.
    ///
    /// Those are different values and the difference is load-bearing. `recipes`
    /// is `visible(merged)`, so `recipes.last` is the oldest event that survived
    /// the mute filter. Paging from that:
    ///
    /// - **degrades** as soon as a prolific author is blocked — `until` sits
    ///   newer than the true oldest held event, so every subsequent page
    ///   re-fetches ground already covered, and it worsens as the muted
    ///   fraction rises;
    /// - **strands the feed entirely** when page one filters to nothing.
    ///   `recipes` is empty, so the cursor is nil and `loadMore` returns at its
    ///   guard; `load` no-ops because `hasLoaded` is true; `refresh` re-fetches
    ///   page one with `until: nil` and filters it away again. Empty forever,
    ///   with no control that advances it, and it reads to the member as
    ///   "there are no recipes."
    ///
    /// The cursor is a fact about what we **fetched**; visibility is a fact
    /// about what we **display**. They must not be the same value, and they
    /// diverge exactly when a member has exercised a mute.
    ///
    /// Internal rather than private so the divergence has a test that can fail.
    var oldestHeldCreatedAt: Int? {
        byCoordinate.values.map(\.createdAt).min()
    }

    /// §7.4 / §7.5 — one submit path. The previous job is cancelled before the
    /// next REQ is issued, so a burst of state changes cannot fan out into
    /// parallel identical filters on the same connections.
    ///
    /// `isLoading` is raised **synchronously here**, not inside the job: the
    /// job body does not start until the current runloop turn yields, so a
    /// flag raised in there would still be false for every caller in that same
    /// turn and the callers' guards would not hold.
    ///
    /// Only the newest job lowers it. A cancelled predecessor resuming later
    /// must not report its successor as finished — that would unstick the
    /// callers' guards mid-query and let the re-issue happen anyway.
    private func submit(_ work: @escaping @MainActor () async -> Void) {
        inFlight?.cancel()
        filling?.cancel()
        isFilling = false
        submitGeneration += 1
        let generation = submitGeneration
        isLoading = true
        inFlight = Task { @MainActor in
            await work()
            if generation == self.submitGeneration { self.isLoading = false }
        }
    }

    /// The feed query, from the format seam rather than a literal here — so the
    /// kind, the `#t` values and the paging window have exactly one definition
    /// and a second format changes them in one place.
    func feedFilter(limit: Int, until: Int? = nil) -> NostrFilter {
        format.feedFilter(limit: limit, until: until)
    }

    /// Fetch one page, store it, and note how far down it reached. With `filling`,
    /// its recipes wait in ``found`` instead of going into the feed.
    private func fetchPage(until: Int?, limit: Int, filling: Bool = false) async -> PageEnd {
        let filter = feedFilter(limit: limit, until: until)
        // `waitForAllRelays: true` is the code-level form of the uneven-union
        // rule. The default breaks shortly after the FIRST relay's EOSE, which
        // on a union whose coverage is uneven by design turns "one fast relay
        // answered" into the entire feed.
        let answer: [NostrEvent]?
        let answered: Int
        var blocked: [String: Int] = [:]
        if let fetchFeed {
            answer = await fetchFeed(filter)
            answered = fetchFeedAnswered()
        } else {
            let outcome = await RelayPool.queryReportingAuth(
                relays: relays,
                filter: filter,
                timeout: 12,
                waitForAllRelays: true,
                eachRelayOnce: true
            )
            blocked = outcome.blocked
            answered = outcome.relaysResponded
            answer = outcome.events.isEmpty && blocked.isEmpty && answered == 0 ? nil : outcome.events
        }

        // A cancelled job must not publish its results over a newer one.
        guard !Task.isCancelled else { return .failed }

        let events = answer ?? []
        if filling { found += events } else { ingest(events) }
        hasLoaded = true
        // Stored before it counts as fetched, or closing the app in between would
        // lose these recipes for good.
        do {
            try await persist(events.filter { !HiddenRecipes.isHidden($0) })
        } catch {
            storeFailed = true
        }
        // Logging out meanwhile deleted them and cleared the coverage.
        guard !Task.isCancelled else { return .failed }
        guard var answer else { return .failed }
        // Some relays ignore `until` and send their newest again. Those say nothing about this page.
        if let until {
            answer.removeAll { $0.createdAt > until }
            blocked = blocked.filter { $0.value <= until }
        }
        // A short page reaches down to its last recipe. If the relay with most of them
        // was silent, that jumps over them. One that is always silent doesn't count:
        // other pages come back without it.
        let expected = until == nil || mostAnswered == 0 ? relays.count : mostAnswered
        mostAnswered = max(mostAnswered, answered)
        guard let reach = Self.reach(of: answer, blocked: blocked, until: until, limit: limit) else { return .nothingOlder }
        // A recipe dated in the future would make later ones look fetched already.
        let today = now()
        let newest = answer.map(\.createdAt).filter { $0 <= today }.max() ?? reach
        covered.add(top: until ?? newest, bottom: reach)
        if Set(answer.map(\.id)).union(blocked.keys).count < limit, answered < expected { covered.doubted(at: today) }
        saveCoverage()
        return .moved
    }

    /// How far down a page is complete, or nil if nothing older came back.
    ///
    /// Each relay sends its own newest `limit`, and they stop at different dates. Below
    /// the `limit`-th newest of them all, one relay may have recipes it didn't send.
    /// Counted before dropping articles that aren't recipes, as the relays count them.
    /// For the same reason `blocked` holds the dates of what the app blocks.
    static func reach(of events: [NostrEvent], blocked: [String: Int] = [:], until: Int?, limit: Int) -> Int? {
        let dates = blocked.merging(events.map { ($0.id, $0.createdAt) }) { first, _ in first }
            .values.sorted(by: >)
        guard let oldest = dates.last else { return nil }
        let reach = dates.count >= limit ? dates[limit - 1] : oldest
        guard let until else { return reach }
        if oldest >= until, dates.count < limit { return nil }
        // A whole page in one second can't be paged through, so step over it.
        return min(reach, until - 1)
    }

    /// Fold events into the coordinate cache and republish the feed.
    ///
    /// Held and incoming events are merged through ``deduped(_:)`` — the same
    /// comparator, one call — rather than by letting the later write win. That
    /// distinction is the whole point on an uneven union: a page fetched with
    /// `until` can carry an **older** version of a coordinate already on
    /// screen, because the relay that answered this page never received the
    /// edit that a different relay served on the previous page. Overwriting by
    /// arrival order would replace the current recipe with a stale one and the
    /// symptom would be wrong content, not a crash.
    ///
    /// `reset` discards what is held first, so a refresh republishes the union
    /// as it is *now* instead of accumulating events no relay still serves.
    func ingest(_ events: [NostrEvent], reset: Bool = false) {
        let held = reset ? [] : Array(byCoordinate.values)
        let merged = dropDeleted(Self.deduped(held + found + events))
        found = []
        // `merged` is one event per coordinate already; the uniquing closure is
        // belt-and-braces and keeps the first, which is the canonical one.
        byCoordinate = Dictionary(
            merged.map { (Self.coordinate($0), $0) },
            uniquingKeysWith: { first, _ in first }
        )
        recipes = visible(merged)
    }

    // MARK: - Single recipe

    /// Resolve one recipe by coordinate, cache-first, then through the same
    /// union and the same dedup.
    ///
    /// **There are exactly two sources here and that is the contract, not an
    /// omission.** ``byCoordinate`` is the cache; the articles union is the
    /// truth. Anything that resolves a recipe without going through
    /// ``deduped(_:)`` is a second resolution path with its own tiebreaker,
    /// which is the drift this concern exists to prevent.
    ///
    /// Two persistent stores are deliberately **not** consulted:
    ///
    /// - `EventStore.loadAddressable` resolves with `.max(by: createdAt)` and
    ///   **no lower-id tiebreaker** (`EventStore.swift:530`), so two stored
    ///   versions at equal `created_at` resolve by row order. It is also
    ///   persistent, written by ~20 other subsystems, and cleared only on
    ///   logout — and a hit would return without ever asking a relay. An
    ///   addressable event is *replaceable* by definition, so a store with no
    ///   revalidation cannot answer the only question this method asks: an
    ///   author fixes a wrong quantity and a reader whose device holds the old
    ///   copy keeps reading the wrong quantity until they log out. Reachable
    ///   exactly on the cold deep link — which is what an `naddr` share is.
    /// - `ArticleCache` fans out to a hardcoded relay list that is not the
    ///   articles union (it misses `relay.noswhere.com` and adds five relays
    ///   this union does not carry), and its `store()` keeps the
    ///   **first-seen** event when two relays disagree at equal `created_at` —
    ///   the exact nondeterminism the NIP-01 tiebreaker exists to remove.
    ///
    /// Offline resolution is a real thing to want, but it is a *fallback after*
    /// the union comes back empty, not a source consulted before it, and it
    /// needs a tiebreaker of its own. That is a different concern's design.
    func requestRecipe(author: String, dTag: String) async -> NostrEvent? {
        if HiddenRecipes.isHidden(kind: RecipeParser.recipeKind, pubkey: author, dTag: dTag) {
            return nil
        }
        let key = Self.coordinate(kind: RecipeParser.recipeKind, author: author, dTag: dTag)
        if ReportedContent.shared.isHidden(coordinate: key) { return nil }
        if let cached = byCoordinate[key] ?? tagByCoordinate[key] ?? heldByProfileSession(key) ?? heldByPack(key) {
            return isReported(cached) ? nil : cached
        }

        let filter = format.coordinateFilter(author: author, dTag: dTag)
        let events = await RelayPool.query(
            relays: relays,
            filter: filter,
            timeout: 12,
            waitForAllRelays: true
        )

        guard let winner = dropDeleted(Self.deduped(events)).first(where: { Self.coordinate($0) == key }) else {
            return nil
        }
        if isReported(winner) { return nil }
        byCoordinate[key] = winner
        return winner
    }

    /// The cached event for a coordinate, without touching the network.
    /// Checks the main-feed map first, then the active tag session — so a
    /// card opened from a category feed is cache-first without moving the
    /// main feed's paging cursor.
    func cached(author: String, dTag: String) -> NostrEvent? {
        if HiddenRecipes.isHidden(kind: RecipeParser.recipeKind, pubkey: author, dTag: dTag) {
            return nil
        }
        let key = Self.coordinate(kind: RecipeParser.recipeKind, author: author, dTag: dTag)
        if ReportedContent.shared.isHidden(coordinate: key) { return nil }
        guard let cached = byCoordinate[key] ?? tagByCoordinate[key] ?? heldByProfileSession(key) ?? heldByPack(key)
        else { return nil }
        return isReported(cached) ? nil : cached
    }

    // MARK: - Tag feed (Concern 1.7)

    /// Relay filter for one category, from the format seam — `#t` is
    /// `<root>-<tag>` for every recipe root (`zapcooking-italian`,
    /// `nostrcooking-italian`). The per-recipe slug tag collides with that
    /// shape on the wire; ``RecipeParser/matchesCategory(_:_:)`` drops those
    /// after the union answers.
    func tagFeedFilter(tag: String, limit: Int, until: Int? = nil) -> NostrFilter {
        format.tagFeedFilter(tag: tag, limit: limit, until: until)
    }

    /// Oldest event **held** on the tag session, not the oldest shown.
    /// Same mute-cursor reason as ``oldestHeldCreatedAt``.
    var oldestHeldTagCreatedAt: Int? {
        tagByCoordinate.values.map(\.createdAt).min()
    }

    /// Cache-first + union-backed category feed. Clears the previous tag
    /// session (a different chip is a different query) and paints matching
    /// ObjectBox / already-held events before any relay is contacted.
    ///
    /// Own submit path — must not cancel the main-feed job. The Recipes
    /// tab stays mounted while this screen is pushed.
    func loadTagFeed(tag: String, limit: Int = 50) {
        let normalized = RecipeTagCatalog.normalize(tag)
        guard !normalized.isEmpty else { return }

        activeTag = normalized
        tagExhausted = false
        hasTagLoaded = false
        tagByCoordinate = [:]
        tagRecipes = []

        submitTag {
            await self.paintTagFromCache(normalized)
            await self.fetchTagPage(tag: normalized, until: nil, limit: limit, reset: false)
        }
    }

    /// Pull-to-refresh for the active tag. Merges — an empty union must
    /// not blank a cache-painted grid.
    func refreshTagFeed(limit: Int = 50) {
        guard let tag = activeTag else { return }
        tagExhausted = false
        submitTag { await self.fetchTagPage(tag: tag, until: nil, limit: limit, reset: false) }
    }

    /// Page backwards from ``oldestHeldTagCreatedAt``.
    func loadMoreTagFeed(limit: Int = 50) {
        guard !isTagLoading, !tagExhausted, let tag = activeTag,
              let oldest = oldestHeldTagCreatedAt
        else { return }
        submitTag { await self.fetchTagPage(tag: tag, until: oldest, limit: limit, reset: false) }
    }

    /// Local ingest for the active tag. Does not mark the tag feed loaded
    /// and does not open a socket.
    func paintTagFromCache(_ tag: String) async {
        let cached = await seedCache()
        guard !Task.isCancelled, activeTag == tag else { return }
        let held = Array(byCoordinate.values)
        let matches = Self.deduped(cached + held).filter { RecipeParser.matchesCategory($0, tag) }
        guard !matches.isEmpty else { return }
        ingestTag(matches, reset: false)
    }

    /// Fold events into the tag session. Does **not** rewrite ``recipes``
    /// and does **not** move the main feed's paging cursor. Slug-only
    /// matches (`<root>-<dTag>` with no real category) are dropped.
    func ingestTag(_ events: [NostrEvent], reset: Bool = false) {
        guard let tag = activeTag else { return }
        let matching = events.filter { RecipeParser.matchesCategory($0, tag) }
        let held = reset ? [] : Array(tagByCoordinate.values)
        let merged = dropDeleted(Self.deduped(held + matching))
        tagByCoordinate = Dictionary(
            merged.map { (Self.coordinate($0), $0) },
            uniquingKeysWith: { first, _ in first }
        )
        tagRecipes = visible(merged)
    }

    private func submitTag(_ work: @escaping @MainActor () async -> Void) {
        tagInFlight?.cancel()
        tagSubmitGeneration += 1
        let generation = tagSubmitGeneration
        isTagLoading = true
        tagInFlight = Task { @MainActor in
            await work()
            if generation == self.tagSubmitGeneration { self.isTagLoading = false }
        }
    }

    // MARK: - Authored feed (Concern 3.2 — My Kitchen Published)

    /// Relay filter for one author's recipes, from the format seam.
    func authorFeedFilter(author: String, limit: Int, until: Int? = nil) -> NostrFilter {
        format.authorFeedFilter(author: author, limit: limit, until: until)
    }

    /// Cache-first + union-backed authored feed — the Published tab's one
    /// fetch path. The filter is a repository query (`authorFeedFilter`),
    /// never a view-side `.filter`, so Published inherits the same dedup,
    /// tiebreaker, and HiddenRecipes reduction as everything else.
    ///
    /// One-shot per author, like ``load(limit:)``: SwiftUI re-runs `.task`
    /// on state changes and an identical filter must not re-hit the same
    /// connection (§7.4). ``refreshAuthoredFeed(limit:)`` is the re-query.
    /// Own submit path — must not cancel the main-feed or tag jobs.
    func loadAuthoredFeed(author: String, limit: Int = 100) {
        let trimmed = author.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if activeAuthor == trimmed, hasAuthoredLoaded || isAuthoredLoading { return }

        activeAuthor = trimmed
        hasAuthoredLoaded = false
        authoredByCoordinate = [:]
        authoredRecipes = []

        submitAuthored {
            await self.paintAuthoredFromCache(trimmed)
            await self.fetchAuthoredPage(author: trimmed, limit: limit)
        }
    }

    /// Pull-to-refresh / post-delete re-query for the active author.
    /// Merges — an empty union must not blank a cache-painted grid.
    func refreshAuthoredFeed(limit: Int = 100) {
        guard let author = activeAuthor else { return }
        submitAuthored { await self.fetchAuthoredPage(author: author, limit: limit) }
    }

    /// Local ingest for the authored session: ObjectBox seed plus whatever
    /// the main feed already holds for this author. No socket, does not
    /// mark the session loaded.
    func paintAuthoredFromCache(_ author: String) async {
        let cached = await seedCache()
        guard !Task.isCancelled, activeAuthor == author else { return }
        let held = Array(byCoordinate.values)
        let matches = (cached + held).filter { $0.pubkey == author }
        guard !matches.isEmpty else { return }
        ingestAuthored(matches)
    }

    /// Fold events into the authored session. Does **not** rewrite
    /// ``recipes`` and does not move the main feed's paging cursor. Events
    /// by any other pubkey are dropped — a relay answering an `authors`
    /// filter loosely must not leak someone else's recipe into Published.
    func ingestAuthored(_ events: [NostrEvent], reset: Bool = false) {
        guard let author = activeAuthor else { return }
        let matching = events.filter { $0.pubkey == author }
        let held = reset ? [] : Array(authoredByCoordinate.values)
        let merged = dropDeleted(Self.deduped(held + matching))
        authoredByCoordinate = Dictionary(
            merged.map { (Self.coordinate($0), $0) },
            uniquingKeysWith: { first, _ in first }
        )
        authoredRecipes = visible(merged)
    }

    private func submitAuthored(_ work: @escaping @MainActor () async -> Void) {
        authoredInFlight?.cancel()
        authoredSubmitGeneration += 1
        let generation = authoredSubmitGeneration
        isAuthoredLoading = true
        authoredInFlight = Task { @MainActor in
            await work()
            if generation == self.authoredSubmitGeneration { self.isAuthoredLoading = false }
        }
    }

    private func fetchAuthoredPage(author: String, limit: Int) async {
        let filter = authorFeedFilter(author: author, limit: limit)
        let events = await RelayPool.query(
            relays: relays,
            filter: filter,
            timeout: 12,
            waitForAllRelays: true
        )

        guard !Task.isCancelled, activeAuthor == author else { return }

        let matched = events.filter { $0.pubkey == author }
        ingestAuthored(matched)
        try? await persist(matched.filter { !HiddenRecipes.isHidden($0) })
        hasAuthoredLoaded = true
    }

    // MARK: - Profile sessions (the profile Recipes tab)

    /// Any author's recipes, for the Recipes tab on a profile. Port of
    /// Android's second `AuthoredSession` (`profileAuthored`), with one
    /// difference: iOS stacks profiles on one navigation stack, so there is
    /// a session **per pubkey** rather than one that the next profile
    /// overwrites.
    ///
    /// Deliberately not the My Kitchen slot. ``loadAuthoredFeed(author:limit:)``
    /// holds one author at a time and clears ``authoredRecipes`` when the
    /// author changes — pointing it at someone else's pubkey would blank
    /// Published and make the next ``refreshAuthoredFeed(limit:)`` query the
    /// wrong person. Nothing in this section reads or writes that slot.
    ///
    /// Returns the live session for `author` when a profile already on the
    /// stack holds one, otherwise a new one. The caller owns it: the
    /// repository keeps only a weak reference.
    func profileSession(for author: String) -> RecipeAuthorSession {
        let trimmed = author.trimmingCharacters(in: .whitespacesAndNewlines)
        profileSessions = profileSessions.filter { $0.value.session != nil }
        if let live = profileSessions[trimmed]?.session { return live }
        let session = RecipeAuthorSession(author: trimmed, repository: self)
        profileSessions[trimmed] = WeakAuthorSession(session: session)
        return session
    }

    /// How many profile sessions are still alive. Internal so a test can
    /// assert a session is released with its screen.
    var liveProfileSessionCount: Int { liveProfileSessions.count }

    private var liveProfileSessions: [RecipeAuthorSession] {
        profileSessions.values.compactMap(\.session)
    }

    private func heldByProfileSession(_ coordinate: String) -> NostrEvent? {
        for session in liveProfileSessions {
            if let event = session.byCoordinate[coordinate] { return event }
        }
        return nil
    }

    /// One-shot per session, like ``loadAuthoredFeed(author:limit:)``:
    /// SwiftUI re-runs `.task` on state changes and an identical filter must
    /// not re-hit the same connection (§7.4). Paints ObjectBox and whatever
    /// the main feed holds for this author before the union is contacted.
    ///
    /// One request, `limit` 200, no paging — Android's
    /// `loadProfileAuthoredRecipes`.
    fileprivate func load(_ session: RecipeAuthorSession, limit: Int) {
        guard !session.hasLoaded, !session.isLoading else { return }
        submit(session, limit: limit, paintFirst: true)
    }

    /// Re-query. Merges — an empty union must not blank a painted grid.
    fileprivate func refresh(_ session: RecipeAuthorSession, limit: Int) {
        submit(session, limit: limit, paintFirst: false)
    }

    /// Fold events into one profile session. Events by any other pubkey are
    /// dropped, and the same ``deduped(_:)`` / ``dropDeleted(_:)`` /
    /// ``visible(_:)`` reduction applies as everywhere else: articles and
    /// HiddenRecipes out, one event per coordinate with the newest winning,
    /// muted and reported out.
    fileprivate func ingest(_ events: [NostrEvent], into session: RecipeAuthorSession) {
        let matching = events.filter { $0.pubkey == session.author }
        let merged = dropDeleted(Self.deduped(Array(session.byCoordinate.values) + matching))
        session.byCoordinate = Dictionary(
            merged.map { (Self.coordinate($0), $0) },
            uniquingKeysWith: { first, _ in first }
        )
        session.recipes = visible(merged)
    }

    /// The session's own submit path — it never cancels the main-feed, tag or
    /// My Kitchen jobs, and they never cancel it.
    ///
    /// The task holds the session **weakly** and re-acquires it after each
    /// suspension, so a profile popped mid-fetch releases its session at once
    /// rather than when the relays time out.
    private func submit(_ session: RecipeAuthorSession, limit: Int, paintFirst: Bool) {
        let author = session.author
        guard !author.isEmpty else { return }
        session.inFlight?.cancel()
        session.submitGeneration += 1
        let generation = session.submitGeneration
        session.isLoading = true
        session.inFlight = Task { @MainActor [weak session] in
            if paintFirst {
                let cached = await self.seedCache()
                guard !Task.isCancelled, let session else { return }
                let matches = (cached + Array(self.byCoordinate.values)).filter { $0.pubkey == author }
                if !matches.isEmpty { self.ingest(matches, into: session) }
            }

            let events = await RelayPool.query(
                relays: self.relays,
                filter: self.authorFeedFilter(author: author, limit: limit),
                timeout: 12,
                waitForAllRelays: true
            )

            // A cancelled job must not publish over a newer one, and a
            // session whose screen has gone has nobody to publish to.
            guard !Task.isCancelled, let session else { return }
            let matched = events.filter { $0.pubkey == author }
            self.ingest(matched, into: session)
            try? await self.persist(matched.filter { !HiddenRecipes.isHidden($0) })
            session.hasLoaded = true
            if generation == session.submitGeneration { session.isLoading = false }
        }
    }

    // MARK: - Author delete (Concern 3.2)

    /// Evict an author-deleted coordinate from every session — feed, tag
    /// feed, authored — and record its `created_at` so a laggard relay's
    /// copy cannot resurrect it before the blanked replacement propagates.
    /// Port of Android `RecipeRepository.removeRecipe`.
    ///
    /// Called by the delete UI after `RecipePublisher.delete` returns —
    /// `ingest` drops non-recipes, so the blanked replacement itself cannot
    /// do this eviction (see `RecipePublisher.Environment.applyLocalDeletion`).
    /// `asOf` is the deleted event's own `created_at`: copies dated at or
    /// before it are the deleted version; a strictly newer republish is a
    /// new recipe and passes.
    func removeRecipe(coordinate: String, asOf createdAt: Int) {
        deletedCoordinateStamps[coordinate] = max(
            deletedCoordinateStamps[coordinate] ?? Int.min, createdAt
        )
        byCoordinate.removeValue(forKey: coordinate)
        tagByCoordinate.removeValue(forKey: coordinate)
        authoredByCoordinate.removeValue(forKey: coordinate)
        recipes = visible(Self.deduped(Array(byCoordinate.values)))
        tagRecipes = visible(Self.deduped(Array(tagByCoordinate.values)))
        authoredRecipes = visible(Self.deduped(Array(authoredByCoordinate.values)))
        for session in liveProfileSessions
        where session.byCoordinate.removeValue(forKey: coordinate) != nil {
            session.recipes = visible(Self.deduped(Array(session.byCoordinate.values)))
        }
        for pack in packs { pack.holder?.dropRecipe(coordinate) }
    }

    /// The author deleted this version, or a later one, in this session.
    func isDeleted(_ event: NostrEvent) -> Bool { dropDeleted([event]).isEmpty }

    // MARK: - Recipe packs

    /// Let recipes shown in an open pack be opened. They stay out of ``recipes``,
    /// where they would move ``oldestHeldCreatedAt``.
    func hold(_ pack: any RecipeHolder) {
        packs.removeAll { $0.holder == nil || $0.holder === pack }
        packs.append(WeakRecipeHolder(holder: pack))
    }

    private func heldByPack(_ coordinate: String) -> NostrEvent? {
        packs.lazy.compactMap { $0.holder?.heldRecipe(coordinate) }.first
    }

    /// Drop copies of author-deleted coordinates dated at or before the
    /// deletion stamp. Applied inside every ingest and the network half of
    /// ``requestRecipe(author:dTag:)`` — one reduction, every session.
    private func dropDeleted(_ events: [NostrEvent]) -> [NostrEvent] {
        guard !deletedCoordinateStamps.isEmpty else { return events }
        return events.filter { event in
            guard let stamp = deletedCoordinateStamps[Self.coordinate(event)] else { return true }
            return event.createdAt > stamp
        }
    }

    private func fetchTagPage(tag: String, until: Int?, limit: Int, reset: Bool) async {
        let filter = tagFeedFilter(tag: tag, limit: limit, until: until)
        let heldBefore = Set(tagByCoordinate.keys)
        let events = await RelayPool.query(
            relays: relays,
            filter: filter,
            timeout: 12,
            waitForAllRelays: true
        )

        guard !Task.isCancelled, activeTag == tag else { return }

        let matched = events.filter { RecipeParser.matchesCategory($0, tag) }
        ingestTag(matched, reset: reset)
        try? await persist(matched.filter { !HiddenRecipes.isHidden($0) })
        hasTagLoaded = true
        if until != nil {
            let added = tagByCoordinate.keys.contains { !heldBefore.contains($0) }
            if !added { tagExhausted = true }
        }
    }
}

// MARK: - Profile session state

/// One author's recipes for the Recipes tab on their profile.
///
/// State only — every fetch and every reduction is `RecipeRepository`'s, so a
/// profile cannot grow a second dedup or a second hide list. Obtain one from
/// ``RecipeRepository/profileSession(for:)`` and keep it for as long as the
/// profile screen lives; the repository holds it weakly and forgets it when
/// the screen lets go.
@Observable
@MainActor
final class RecipeAuthorSession {

    /// Hex pubkey whose recipes this session holds. Fixed for its lifetime.
    let author: String

    /// Deduped, visible recipes, newest first. The tab renders this directly.
    fileprivate(set) var recipes: [NostrEvent] = []

    fileprivate(set) var isLoading = false

    /// True once a fetch has completed, whatever it returned — an author with
    /// no recipes must read as "empty", not "never loaded".
    fileprivate(set) var hasLoaded = false

    @ObservationIgnored fileprivate var byCoordinate: [String: NostrEvent] = [:]
    @ObservationIgnored fileprivate var submitGeneration = 0

    /// Internal rather than private so tests can await the fetch.
    @ObservationIgnored fileprivate(set) var inFlight: Task<Void, Never>?

    @ObservationIgnored private weak var repository: RecipeRepository?

    fileprivate init(author: String, repository: RecipeRepository) {
        self.author = author
        self.repository = repository
    }

    /// Cache paint, then one request for up to `limit` recipes. A no-op once
    /// loaded or while loading.
    func load(limit: Int = 200) {
        repository?.load(self, limit: limit)
    }

    /// Ask the relays again and merge what comes back.
    func refresh(limit: Int = 200) {
        repository?.refresh(self, limit: limit)
    }

    /// Fold events in without opening a socket and without marking the
    /// session loaded. For tests and the DEBUG screenshot harness.
    func ingest(_ events: [NostrEvent]) {
        repository?.ingest(events, into: self)
    }
}

private struct WeakAuthorSession {
    weak var session: RecipeAuthorSession?
}

/// A screen that keeps recipes of its own, which can be opened from it.
@MainActor
protocol RecipeHolder: AnyObject {
    func heldRecipe(_ coordinate: String) -> NostrEvent?
    /// Its author has just deleted it.
    func dropRecipe(_ coordinate: String)
}

private struct WeakRecipeHolder {
    weak var holder: (any RecipeHolder)?
}
