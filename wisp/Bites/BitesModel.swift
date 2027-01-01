import Foundation
import Network
import Observation

/// What the Bites screen shows: the feed, without what the cook muted, blocked, reported or
/// deleted, or what this phone couldn't play. Reads on when only a few clips are left.
@Observable
@MainActor
final class BitesModel {
    /// What the screen needs from the app.
    struct Sources {
        /// `retry`: the cook asked for it, so relays that just failed are tried too.
        var feed: (_ hidden: HiddenBites, _ retry: Bool) -> BitesFeed
        var hidden: () -> HiddenBites
        var refreshHidden: () async -> Void
        /// Whether the cook's own mutes, blocks, reports or deletions hide this clip.
        var hides: (Bite) -> Bool
        /// The article at the address, whatever it is.
        var article: (BiteRecipe) async -> NostrEvent?
    }

    private(set) var bites: [Bite] = []
    /// Nothing more is coming.
    private(set) var ended = false
    /// At least one relay answered.
    private(set) var answered = false
    /// Clips were found, also when they have all left the list since.
    private(set) var found = false

    private static let ahead = 5

    @ObservationIgnored private let sources: Sources
    @ObservationIgnored private var feed: BitesFeed?
    @ObservationIgnored private var state = BitesState()
    @ObservationIgnored private var listening: Task<Void, Never>?
    @ObservationIgnored private var reading: Task<Void, Never>?
    @ObservationIgnored private var skipped = Set<String>()
    @ObservationIgnored private var recipes = Set<BiteRecipe>()
    @ObservationIgnored private var page = 0

    init(_ sources: Sources? = nil) { self.sources = sources ?? .app }

    deinit {
        listening?.cancel()
        reading?.cancel()
        if let feed { Task { await feed.stop() } }
    }

    /// Call whenever the screen shows. Coming back to it keeps the list.
    func open() async {
        if feed == nil { load(retry: false) }
        await sources.refreshHidden()
        await feed?.hide(sources.hidden())
    }

    /// Starts over.
    func load(retry: Bool = true) {
        listening?.cancel()
        reading?.cancel()
        reading = nil
        if let feed { Task { await feed.stop() } }
        skipped = []
        page = 0
        let feed = sources.feed(sources.hidden(), retry)
        self.feed = feed
        show(BitesState())
        listening = Task { [weak self] in
            for await state in feed.states {
                guard !Task.isCancelled, let self else { return }
                self.show(state)
            }
        }
        readOn()
    }

    /// The clip on screen, so the next ones are read in time.
    func showing(_ index: Int) {
        page = index
        readOn()
    }

    /// This clip doesn't play here, or is too long. It stays out until Bites starts over.
    func skip(_ id: String) {
        skipped.insert(id)
        refresh()
    }

    /// Something was muted, blocked, reported or deleted.
    func refresh() { show(state) }

    /// The recipe a clip links, once it has been found and is one the app shows. Nil says
    /// nothing: the relays may be slow, so it's looked for again the next time.
    func recipe(of event: NostrEvent) async -> BiteRecipe? {
        guard let recipe = BiteRules.linkedRecipe(event) else { return nil }
        if recipes.contains(recipe) { return recipe }
        // Any article can have such an address.
        guard let article = await sources.article(recipe), RecipeParser.isRecipe(article) else { return nil }
        recipes.insert(recipe)
        return recipe
    }

    private func show(_ new: BitesState) {
        state = new
        bites = new.bites.filter { !skipped.contains($0.id) && !sources.hides($0) }
        ended = new.done && !new.loading
        answered = new.answered
        found = !new.bites.isEmpty
        readOn()
    }

    private func readOn() {
        guard reading == nil, let feed, !ended, bites.count - page < Self.ahead else { return }
        reading = Task { [weak self] in
            await feed.more(Self.ahead)
            let state = await feed.state
            guard !Task.isCancelled, let self else { return }
            self.reading = nil
            // Not from the stream: that may still be a step behind, and it would read on twice.
            self.show(state)
        }
    }
}

extension BitesModel.Sources {
    static var app: Self {
        Self(
            feed: { hidden, retry in BitesFeed(hidden: hidden, ask: PoolBiteRelays(retry: retry).ask) },
            hidden: { HiddenBitesList.shared.hidden },
            refreshHidden: { await HiddenBitesList.shared.refresh() },
            hides: { bite in
                ReportedContent.shared.isHidden(bite.event)
                    // A newer version of a reported clip is the same clip.
                    || ReportedContent.shared.isHidden(coordinate: bite.id)
                    || BitesList.isMuted(bite.event, by: MuteRepository.shared)
                    // A relay can keep serving it. Only its creator's own request counts.
                    || DeletionTracker.shared.isDeleted(eventId: bite.event.id, author: bite.event.pubkey)
            },
            article: { await RecipeRepository.shared.requestRecipe(author: $0.author, dTag: $0.dTag) }
        )
    }
}

/// What the Bites screen works out about its list.
enum BitesList {
    /// Whether the clip at `index` loads: the one on screen, and one ahead so a swipe doesn't
    /// start with a wait. Nothing loads behind another page.
    static func loads(_ index: Int, page: Int, showing: Bool) -> Bool {
        showing && (index == page || index == page + 1)
    }

    /// The website's address for a clip, with up to three relays to find it on.
    static func shareUrl(_ bite: Bite) -> URL? {
        let event = bite.event
        let hints = Array(bite.relays.filter { $0.hasPrefix("wss://") }.prefix(3))
        // A kind 22 event can carry a `d` too, but relays only replace by it for 34236.
        let dTag = event.kind == BiteRules.kind ? BiteRules.dTag(of: event) : ""
        let code: String?
        if !dTag.isEmpty {
            code = Nip19.naddrEncode(kind: event.kind, pubkeyHex: event.pubkey, dTag: dTag, relays: hints)
        } else if let id = Hex.decode(event.id), let author = Hex.decode(event.pubkey) {
            code = Nip19.neventEncode(eventId32: Array(id), relays: hints, author32: Array(author), kind: event.kind)
        } else {
            code = nil
        }
        return code.flatMap { URL(string: "https://zap.cooking/\($0)") }
    }

    static func title(_ event: NostrEvent) -> String {
        (BiteRules.value("title", in: event) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func isMuted(_ event: NostrEvent, by mutes: MuteRepository) -> Bool {
        // The title is what a viewer reads, so word mutes cover it too.
        mutes.isBlocked(event.pubkey) || mutes.isThreadMuted(event.id)
            || mutes.containsMutedWord("\(title(event))\n\(event.content)")
    }

    /// 34236 clips can be edited, so the report and its hiding name the clip and not just this version.
    static func report(_ event: NostrEvent) -> ReportTarget {
        var target = ReportTarget.event(event)
        if event.kind == BiteRules.kind { target.coordinate = BiteRules.clipKey(event) }
        return target
    }

    /// Where to go when the clip on page `from` has left the list, or when `from` was the page
    /// after the last one: the next clip still there, or else what follows the last one before.
    static func pageAfter(_ before: [String], _ now: [String], from: Int) -> Int {
        let at = Dictionary(now.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        for id in before.dropFirst(from) { if let index = at[id] { return index } }
        for id in before.prefix(from).reversed() { if let index = at[id] { return index + 1 } }
        return 0
    }
}

/// The sound in Bites: off at first, then as the cook left it until the app closes.
@Observable
@MainActor
final class BitesSound {
    static let shared = BitesSound()
    var muted = true
}

/// Whether the phone has a connection, while `watch` runs.
@Observable
@MainActor
final class BitesConnection {
    private(set) var online = true

    func watch() async {
        for await path in NWPathMonitor() { online = path.status != .unsatisfied }
    }
}
