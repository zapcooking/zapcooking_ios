import Foundation

/// Which comments show under a recipe, and in what order. Same rules as the website's
/// `CommentThread.svelte` and Android's `RecipeComments.kt`.
nonisolated enum RecipeComments {

    struct Row: Identifiable, Equatable {
        let event: NostrEvent
        /// 0 for a comment on the recipe itself.
        let depth: Int
        /// Who wrote the comment this one answers. Nil when it answers the recipe.
        let answers: String?

        var id: String { event.id }

        static func == (a: Row, b: Row) -> Bool {
            a.event.id == b.event.id && a.depth == b.depth && a.answers == b.answers
        }
    }

    /// The site's block lists, in lowercase.
    struct Blocked: Equatable {
        var authors: Set<String> = []
        var ids: Set<String> = []

        func has(_ event: NostrEvent) -> Bool {
            ids.contains(event.id.lowercased()) || authors.contains(event.pubkey.lowercased())
        }
    }

    /// Replies below this level aren't indented further.
    static let maxIndent = 4

    static func coordinate(author: String, dTag: String) -> String {
        "\(RecipeParser.recipeKind):\(author):\(dTag)"
    }

    /// Relays aren't trusted to have filtered: `event` must name the recipe itself.
    static func belongsTo(_ event: NostrEvent, coordinate: String) -> Bool {
        Nip22.isComment(event)
            && event.tags.contains { $0.count >= 2 && $0[0] == "A" && $0[1] == coordinate }
    }

    /// The comment `event` answers, or nil when it answers the recipe itself.
    static func parentId(_ event: NostrEvent) -> String? {
        Nip22.parentKind(of: event) == Nip22.kindComment ? Nip22.parentEventId(of: event) : nil
    }

    /// Oldest first, with replies under the comment they answer, and nothing folded away.
    ///
    /// - `blocked` comments go, and every reply under them too, as on the website.
    /// - `hidden` comments (deleted by their author, or by someone the cook muted) go
    ///   alone. Their replies stay, under the nearest comment above that still shows.
    static func arrange(
        _ events: some Collection<NostrEvent>, blocked: Blocked = Blocked(),
        hidden: (NostrEvent) -> Bool = { _ in false }
    ) -> [Row] {
        let byId = Dictionary(events.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })

        var removed: [String: Bool] = [:]
        func isRemoved(_ event: NostrEvent) -> Bool {
            // Up to the first comment already decided, then the same answer for all of them.
            var path = Set<String>()
            var at: NostrEvent? = event
            var answer = false
            while let current = at {
                if let known = removed[current.id] { answer = known; break }
                guard path.insert(current.id).inserted else { break }
                let parent = parentId(current)
                if blocked.has(current) { answer = true; break }
                // When no relay sent the parent, the reply still says which it was, and whose.
                if let parent, byId[parent] == nil {
                    let author = Nip22.parentAuthor(of: current)?.lowercased() ?? ""
                    answer = blocked.ids.contains(parent.lowercased()) || blocked.authors.contains(author)
                    break
                }
                at = parent.flatMap { byId[$0] }
            }
            for id in path { removed[id] = answer }
            return answer
        }

        let shown = byId.values.filter { !isRemoved($0) && !hidden($0) }
            .sorted { ($0.createdAt, $0.id) < ($1.createdAt, $1.id) }
        let shownIds = Set(shown.map(\.id))

        /// Nil: it goes under the recipe itself.
        func shownParent(_ event: NostrEvent) -> String? {
            var passed: Set<String> = [event.id]
            var parent = parentId(event)
            while let id = parent, !shownIds.contains(id), passed.insert(id).inserted {
                parent = byId[id].flatMap(parentId)
            }
            return parent.flatMap { shownIds.contains($0) && $0 != event.id ? $0 : nil }
        }

        var top: [NostrEvent] = []
        var replies: [String: [NostrEvent]] = [:]
        for event in shown {
            if let parent = shownParent(event) { replies[parent, default: []].append(event) } else { top.append(event) }
        }

        var rows: [Row] = []
        var placed = Set<String>()
        func place(_ event: NostrEvent) {
            // A list, not recursion: anyone can publish a very long chain of replies.
            var waiting = [(event: event, depth: 0)]
            while let next = waiting.popLast() {
                guard placed.insert(next.event.id).inserted else { continue }
                rows.append(Row(event: next.event, depth: next.depth, answers: answeredAuthor(next.event, byId)))
                for reply in (replies[next.event.id] ?? []).reversed() {
                    waiting.append((event: reply, depth: next.depth + 1))
                }
            }
        }
        top.forEach(place)
        // Comments that answer each other in a circle would otherwise never show.
        shown.forEach { if !placed.contains($0.id) { place($0) } }
        return rows
    }

    private static func answeredAuthor(_ event: NostrEvent, _ byId: [String: NostrEvent]) -> String? {
        parentId(event).flatMap { byId[$0]?.pubkey ?? Nip22.parentAuthor(of: event) }
    }
}
