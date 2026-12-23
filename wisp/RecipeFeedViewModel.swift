import Foundation
import Observation

/// The Recipes tab — an observer over ``RecipeRepository`` that spreads each
/// author through the grid.
///
/// Contract (`ZAPCOOKING_IOS_BUILD.md` §Phase 1 / 1.5 + §7.4 + §4.1):
/// - One-shot ``start()``. SwiftUI re-runs `.task` on state changes; a second
///   call is a no-op so an identical filter never re-hits the same connection
///   (99 events, then 0 twelve seconds later).
/// - Pull-to-refresh is the only re-query path.
/// - The repository paints ObjectBox before any relay is contacted. This type
///   does not query relays, does not dedupe, and does not own an error
///   surface — a silent union is not an error.
///
/// The author limit (``RecipeFeedSpread``) is applied here and not in the
/// repository, whose list and paging cursor stay complete. A recipe over the
/// limit is held until a later block has room for it. While any are held:
/// - older pages keep loading, one at a time, when the end of the grid is on
///   screen or fewer than one block of cards is showing. No card appears for a
///   page that adds only held recipes, so scrolling alone would never ask again.
/// - they are released, in ranking order, when there is nothing older, when no
///   relay answered, or when ``openingPageLimit`` pages haven't filled the first
///   block. Scrolling can still ask for more after that.
///
/// When the repository fills a gap above older recipes, they go in ranking order
/// from the top. If the reader has scrolled down, they go in below what is on
/// screen instead, so nothing moves under them. Older pages wait for the fill.
@Observable
@MainActor
final class RecipeFeedViewModel {

    /// Prefetch margin (in tiles) for scroll-end pagination — fire the next
    /// page once a visible tile is within this many items of the end.
    /// Matches Android `LOAD_MORE_PREFETCH`.
    static let loadMorePrefetch = 6

    /// How many pages may be loaded to fill the first block. Same as web.
    static let openingPageLimit = 8

    /// Not ignored: the view reads ``events`` / ``isLoading`` / ``hasLoaded``
    /// through this, so Observation must see the repository mutate.
    private let repository: RecipeRepository
    @ObservationIgnored private var started = false

    /// Derived from `repository.recipes` by ``sync()``, so it isn't observed itself.
    @ObservationIgnored private var order = RecipeFeedOrder<NostrEvent>(
        key: RecipeRepository.coordinate, author: \.pubkey
    )
    /// The repository version ``order`` was last built from.
    @ObservationIgnored private var syncedVersion: Int?
    /// The event id of every recipe in ``order``, by coordinate.
    @ObservationIgnored private var known: [String: String] = [:]
    /// A pull-to-refresh hasn't been arranged yet.
    @ObservationIgnored private var arrangeFromTop = false
    /// Where the page being loaded started. Nil when no page is loading.
    @ObservationIgnored private var pageCursor: Int?
    @ObservationIgnored private var openingPages = 0
    /// Event ids of the cards on screen.
    @ObservationIgnored private var onScreen: Set<String> = []
    /// Cards that have left the screen since one last appeared. When a recipe is
    /// opened over the grid they all leave, and this is where the reader was.
    @ObservationIgnored private var leftScreen: Set<String> = []
    @ObservationIgnored private var syncedFills = 0
    /// Waits for the repository's current job. Internal so tests can await it.
    @ObservationIgnored private(set) var settling: Task<Void, Never>?

    /// Bumped when held recipes are released, which changes nothing in the repository.
    private var releases = 0

    init(repository: RecipeRepository? = nil) {
        self.repository = repository ?? RecipeRepository.shared
    }

    /// Deduped, mute-filtered events with each author spread through them.
    /// The card parses title / image from tags.
    var events: [NostrEvent] {
        _ = releases
        sync()
        return order.cards
    }

    /// Loaded, but over the author limit for the block still being filled.
    var heldCount: Int {
        _ = releases
        sync()
        return order.held.count
    }

    var isLoading: Bool { repository.isLoading }

    /// True once a load has completed, whatever the event count.
    var hasLoaded: Bool { repository.hasLoaded }

    /// Still fetching the first window, and nothing is on screen yet.
    /// Distinct from ``isEmpty`` — a slow union must not look like
    /// "no recipes yet."
    var isAwaitingFirstPaint: Bool { events.isEmpty && !hasLoaded }

    /// A completed load that found nothing. Only this state shows
    /// "No recipes yet."
    var isEmpty: Bool { events.isEmpty && hasLoaded }

    /// One-shot. Cache-seed + first query live inside ``RecipeRepository/load()``.
    func start() {
        guard !started else { return }
        started = true
        repository.load()
        settleWhenIdle()
    }

    func refresh() async {
        pageCursor = nil
        openingPages = 0
        arrangeFromTop = true
        repository.refresh()
        let refreshing = repository.inFlight
        settleWhenIdle()
        await refreshing?.value
    }

    func loadMore() {
        guard !repository.isLoading, !repository.isFilling, let cursor = repository.pageCursor else { return }
        sync()
        if order.cards.count < RecipeFeedSpread.block { openingPages += 1 }
        pageCursor = cursor
        let pagesBefore = repository.finishedPages
        repository.loadMore()
        settleWhenIdle(pagesBefore: pagesBefore)
    }

    /// Scroll-end trigger. Safe to call from every visible tile — the
    /// repository is single-flight and no-ops while a job is running.
    func tileAppeared(_ event: NostrEvent) {
        onScreen.insert(event.id)
        leftScreen = []
        if isEndOnScreen { loadMore() }
    }

    func tileDisappeared(_ event: NostrEvent) {
        onScreen.remove(event.id)
        leftScreen.insert(event.id)
    }

    /// The last card the reader can see, or nil at the top of the grid.
    private var readingAt: Int? {
        let seen = onScreen.isEmpty ? leftScreen : onScreen
        guard let first = order.cards.first, !seen.contains(first.id) else { return nil }
        return order.cards.lastIndex { seen.contains($0.id) }
    }

    private var isEndOnScreen: Bool {
        events.suffix(Self.loadMorePrefetch).contains { onScreen.contains($0.id) }
    }

    // MARK: - Arranging

    /// Bring ``order`` up to date with the repository. Cheap when nothing changed.
    private func sync() {
        let version = repository.recipesVersion
        let refreshDone = arrangeFromTop && !repository.isLoading
        guard version != syncedVersion || refreshDone else { return }
        let ranked = repository.recipes
        let changed = ranked.filter { known[RecipeRepository.coordinate($0)] != $0.id }
        // A page only adds recipes at or before its cursor. Anything newer came
        // from somewhere else (a refresh, the member publishing) and belongs at
        // the top, as it always has.
        let newAtTop = changed.contains { event in pageCursor.map { event.createdAt > $0 } ?? true }
        let filled = repository.fills != syncedFills
        syncedFills = repository.fills
        if filled, !arrangeFromTop, let last = readingAt {
            order.arrangeBelow(last, ranked)
        } else if arrangeFromTop || newAtTop {
            order.arrangeFromTop(ranked)
        } else {
            order.keepShown(ranked)
        }
        known = Dictionary(
            ranked.map { (RecipeRepository.coordinate($0), $0.id) }, uniquingKeysWith: { first, _ in first }
        )
        syncedVersion = version
        if refreshDone { arrangeFromTop = false }
    }

    // MARK: - Held recipes

    /// Once the repository is idle, decide what the held recipes need. Another
    /// screen can refresh the shared repository and cancel our page, so this
    /// waits for whichever job is last.
    private func settleWhenIdle(pagesBefore: Int? = nil) {
        settling?.cancel()
        settling = Task { [weak self] in
            while let self, self.repository.isLoading || self.repository.isFilling,
                  let job = self.repository.isLoading ? self.repository.inFlight : self.repository.filling {
                await job.value
            }
            guard let self, !Task.isCancelled else { return }
            self.settle(pagesBefore: pagesBefore)
        }
    }

    private func settle(pagesBefore: Int?) {
        sync()
        pageCursor = nil
        if let pagesBefore, repository.finishedPages > pagesBefore, repository.lastPageEnd != .moved {
            return releaseHeld()
        }
        let openingShort = order.cards.count < RecipeFeedSpread.block
        if openingShort, openingPages >= Self.openingPageLimit {
            releaseHeld()
        } else if (openingShort && !order.held.isEmpty) || isEndOnScreen {
            // Even with nothing held: a page of recipes we had adds no card, so
            // nothing would appear to ask for the next one.
            loadMore()
        }
    }

    private func releaseHeld() {
        guard !order.held.isEmpty else { return }
        order.keepShown(repository.recipes, releaseHeld: true)
        releases += 1
    }
}
