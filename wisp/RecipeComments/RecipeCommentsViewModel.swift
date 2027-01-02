import Foundation

/// What recipe comments need from the rest of the app, replaceable in tests.
struct RecipeCommentsEnvironment {
    var reader: RelayReader
    /// Where to look for comments on this author's recipes.
    var relays: (_ author: String) async -> [String]
    var blockList: CommentBlockList
    /// What this screen found deleted, now or on an earlier visit.
    var deleted: DeletedComments
    /// Its own author deleted it, as far as this phone already knows.
    var isDeleted: (NostrEvent) -> Bool
    /// The cook's own blocks, muted words, reports and other filters.
    var isHidden: (NostrEvent) -> Bool
    var keep: ([NostrEvent]) -> Void
    var profiles: (_ pubkeys: [String]) async -> [String: ProfileData]

    static var live: RecipeCommentsEnvironment {
        RecipeCommentsEnvironment(
            reader: RelayReader(),
            relays: { author in
                // Where comments are sent: the recipe author's relays and the commenter's
                // own, and the relays recipes are read from.
                let read = await RelayListRepository.shared.getReadRelays(author)
                var own: [String] = []
                if let me = NostrKey.load()?.pubkey { own = await RelayListRepository.shared.getWriteRelays(me) }
                return read + RelayDefaults.defaults + RelayDefaults.articles + own
            },
            blockList: .shared,
            deleted: .shared,
            // Strict: anyone can publish a delete request for someone else's comment.
            isDeleted: { DeletionTracker.shared.isDeleted(eventId: $0.id, author: $0.pubkey) },
            isHidden: { event in
                ReportedContent.shared.isHidden(event)
                    // The filter's own deletion check also accepts a stranger's request.
                    || SafetyFilter.shared.dropReason(event: event, context: .feed, checksDeletion: false) != nil
            },
            keep: { events in Task { await EventPersistQueue.shared.enqueue(events) } },
            profiles: { await ProfileRepository.shared.ensure($0) }
        )
    }
}

/// The comments under one recipe: kind 1111 events that name the recipe's address, so
/// they stay when the recipe is edited. Reading only.
@Observable
@MainActor
final class RecipeCommentsViewModel {
    enum Status {
        case loading
        /// At least one relay answered, so finding nothing means there is nothing.
        case loaded
        /// No relay answered.
        case failed
    }

    private(set) var status = Status.loading
    private(set) var rows: [RecipeComments.Row] = []
    private(set) var profiles: [String: ProfileData] = [:]

    @ObservationIgnored private let env: RecipeCommentsEnvironment
    @ObservationIgnored private var coordinate: String?
    @ObservationIgnored private var author = ""
    @ObservationIgnored private var held: [String: NostrEvent] = [:]
    @ObservationIgnored private var askedDeletion: Set<String> = []
    @ObservationIgnored private var askedProfiles: Set<String> = []
    @ObservationIgnored private var deletionTask: Task<Void, Never>?
    @ObservationIgnored private var rebuildTask: Task<Void, Never>?
    @ObservationIgnored private var generation = 0

    private enum Timing {
        /// After the first relay's answer, how long the others get before that answer
        /// counts for the screen. They're still read to the end.
        static let others: TimeInterval = 1.5
        static let batch: TimeInterval = 0.3
        static let limit: TimeInterval = 15
    }
    private static let deletionBatch = 100

    init(env: RecipeCommentsEnvironment? = nil) { self.env = env ?? .live }

    /// Loads the comments, or looks for new ones when they were loaded before.
    /// Cancelling it leaves what's on screen.
    func load(author: String, dTag: String) async {
        let coordinate = RecipeComments.coordinate(author: author, dTag: dTag)
        if self.coordinate != coordinate {
            self.coordinate = coordinate
            self.author = author
            held = [:]
            rows = []
            status = .loading
        }
        await read()
    }

    /// The cook tapped "Try again".
    func retry() async {
        guard coordinate != nil else { return }
        await read()
    }

    /// The screen went away.
    func stop() {
        generation += 1
        deletionTask?.cancel()
        deletionTask = nil
        rebuildTask?.cancel()
        rebuildTask = nil
    }

    private func read() async {
        guard let coordinate else { return }
        stop()
        let mine = generation
        if status != .loaded { status = .loading }
        // Someone may have deleted theirs, or made a profile, since the last time.
        askedDeletion = []
        askedProfiles = Set(profiles.keys)
        rebuild()

        async let lists: Void = refreshBlockList(mine)
        await readComments(coordinate, mine)
        await lists
    }

    private func refreshBlockList(_ mine: Int) async {
        await env.blockList.refresh()
        if mine == generation { rebuild() }
    }

    private func readComments(_ coordinate: String, _ mine: Int) async {
        let relays = PlannerRelays(own: PlannerRelays.clean(await env.relays(author)), extra: [])
        guard mine == generation, !Task.isCancelled else { return }

        var settling: Task<Void, Never>?
        let result = await env.reader.read(
            [coordinate], prefix: "recipe-comments",
            filters: [NostrFilter(kinds: [Nip22.kindComment], capitalATags: [coordinate], limit: 500)],
            relays: relays, everyRelay: true, limit: Timing.limit,
            item: { RecipeComments.belongsTo($0, coordinate: coordinate) ? coordinate : nil },
            onEvent: { [self] _, event in if mine == generation { take(event) } },
            onFinished: { [self] _ in
                // One relay's answer is enough. The others get a moment, not the full wait.
                guard settling == nil else { return }
                settling = Task { [self] in
                    try? await env.reader.clock.sleep(Timing.others)
                    if !Task.isCancelled, mine == generation { finish(.loaded) }
                }
            }
        )
        settling?.cancel()
        guard mine == generation, !Task.isCancelled else { return }
        if result[coordinate]?.finished.isEmpty == false {
            finish(.loaded)
        } else if status == .loading {
            // A refresh that failed says nothing: what was loaded is still there.
            finish(.failed)
        }
    }

    /// The rows come first, so "no comments" can never be shown next to a comment that
    /// just hasn't been drawn yet.
    private func finish(_ new: Status) {
        rebuild()
        if status != new { status = new }
    }

    /// A comment written on this phone, once a relay has it. Not a private one: this screen shows
    /// what the relays have, and asks them about each comment.
    func published(_ event: NostrEvent) {
        guard coordinate != nil, !PrivateInteractionStore.shared.contains(event.id) else { return }
        take(event)
    }

    private func take(_ event: NostrEvent) {
        guard let coordinate, RecipeComments.belongsTo(event, coordinate: coordinate), held[event.id] == nil else { return }
        held[event.id] = event
        env.keep([event])
        rebuildSoon()
    }

    /// Comments arrive in bursts: once for each burst.
    private func rebuildSoon() {
        guard rebuildTask == nil else { return }
        rebuildTask = Task {
            await Task.yield()
            if !Task.isCancelled { rebuild() }
        }
    }

    /// Also call it when the cook's filters change, or something was deleted.
    func rebuild() {
        rebuildTask?.cancel()
        rebuildTask = nil
        env.deleted.add(held.values.filter(env.isDeleted).map(\.id))
        let new = RecipeComments.arrange(held.values, blocked: env.blockList.blocked) { event in
            env.deleted.has(event.id) || env.isHidden(event)
        }
        if new != rows { rows = new }
        loadProfiles()
        askAboutDeletionSoon()
    }

    // MARK: - Deleted comments

    private func askAboutDeletionSoon() {
        guard deletionTask == nil, held.keys.contains(where: { !askedDeletion.contains($0) }) else { return }
        let mine = generation
        deletionTask = Task {
            try? await env.reader.clock.sleep(Timing.batch)
            while !Task.isCancelled, mine == generation {
                let next = Array(held.values.filter { !askedDeletion.contains($0.id) }.prefix(Self.deletionBatch))
                if next.isEmpty { break }
                askedDeletion.formUnion(next.map(\.id))
                await askAboutDeletion(of: next, mine)
            }
            // `stop` already cleared it when this one was cancelled.
            if !Task.isCancelled { deletionTask = nil }
        }
    }

    private func askAboutDeletion(of comments: [NostrEvent], _ mine: Int) async {
        let relays = PlannerRelays(own: PlannerRelays.clean(await env.relays(author)), extra: [])
        guard mine == generation, !Task.isCancelled else { return }
        let authors = Dictionary(comments.map { ($0.id, $0.pubkey) }, uniquingKeysWith: { first, _ in first })
        _ = await env.reader.read(
            [0], prefix: "recipe-comments-deleted",
            filters: [NostrFilter(
                kinds: [Nip09.kindDeletion], authors: Set(authors.values).sorted(), eTags: comments.map(\.id)
            )],
            relays: relays, everyRelay: true, limit: Timing.limit,
            item: { $0.kind == Nip09.kindDeletion ? 0 : nil },
            onEvent: { [self] _, event in
                guard mine == generation else { return }
                // Only the comment's own author counts.
                let ids = Nip09.deletedEventIds(event).filter { authors[$0] == event.pubkey }
                guard !ids.isEmpty else { return }
                env.deleted.add(ids)
                rebuildSoon()
            }
        )
    }

    // MARK: - Names

    private func loadProfiles() {
        let wanted = Set(rows.flatMap { [$0.event.pubkey] + ($0.answers.map { [$0] } ?? []) }).subtracting(askedProfiles)
        guard !wanted.isEmpty else { return }
        askedProfiles.formUnion(wanted)
        Task {
            let found = await env.profiles(wanted.sorted())
            profiles.merge(found) { _, new in new }
        }
    }

    /// The name, or a short version of the key when there's no profile.
    func name(_ pubkey: String) -> String {
        profiles[pubkey]?.displayString ?? Nip19.shortNpub(hex: pubkey)
    }
}
