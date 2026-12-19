import Foundation

/// Author spread in the Recipes grid: no author takes more than
/// ``perAuthor`` of any block of ``block`` cards, from the top down.
///
/// Port of web's `arrangeFeed` (`src/lib/discovery/authorCap.ts`, zapcooking/frontend
/// #1082). It covers every author, by pubkey, and only reorders: a recipe over
/// the limit for its block moves to the next one, ahead of anything it outranks.
/// Only the Recipes grid uses it. Search, tag feeds, profiles and links don't.
enum RecipeFeedSpread {
    static let perAuthor = 4
    static let block = 20

    /// `shown` stays exactly where it is, and `ranked` is arranged after it.
    ///
    /// The last block may be short: recipes over the limit for it are held until
    /// more arrive. With `releaseHeld` they follow in ranking order instead.
    static func arrange<T>(
        _ ranked: [T],
        after shown: [T] = [],
        author: (T) -> String,
        perAuthor: Int = perAuthor,
        block: Int = block,
        releaseHeld: Bool = false
    ) -> (cards: [T], held: [T]) {
        var cards = shown
        var counts: [String: Int] = [:]
        for item in shown.suffix(shown.count % block) { counts[author(item), default: 0] += 1 }
        var room = block - shown.count % block
        var waiting: [T] = []
        var next = 0

        while true {
            var stillWaiting: [T] = []
            func place(_ item: T) {
                let pubkey = author(item)
                if counts[pubkey, default: 0] < perAuthor {
                    counts[pubkey, default: 0] += 1
                    cards.append(item)
                    room -= 1
                } else {
                    stillWaiting.append(item)
                }
            }
            var index = 0
            while index < waiting.count, room > 0 {
                place(waiting[index])
                index += 1
            }
            stillWaiting.append(contentsOf: waiting[index...])
            while next < ranked.count, room > 0 {
                place(ranked[next])
                next += 1
            }
            waiting = stillWaiting
            // A short block: everything left is over the limit for it.
            if room > 0 { break }
            if waiting.isEmpty, next == ranked.count { break }
            room = block
            counts = [:]
        }
        return releaseHeld ? (cards + waiting, []) : (cards, waiting)
    }
}

/// The grid's order as it changes: what is on screen, and what is held back.
struct RecipeFeedOrder<T> {
    private(set) var cards: [T] = []
    private(set) var held: [T] = []
    private let key: (T) -> String
    private let author: (T) -> String

    init(key: @escaping (T) -> String, author: @escaping (T) -> String) {
        self.key = key
        self.author = author
    }

    /// First load and pull-to-refresh: start again from the top of the ranking.
    mutating func arrangeFromTop(_ ranked: [T]) {
        (cards, held) = RecipeFeedSpread.arrange(ranked, author: author)
    }

    /// A fill finished while someone was reading further down. Cards up to `last`
    /// stay where they are, and everything else is arranged again below them.
    mutating func arrangeBelow(_ last: Int, _ ranked: [T]) {
        cards = Array(cards.prefix(last + 1))
        keepShown(ranked)
    }

    /// Anything else: cards already shown keep their order, and only what is new
    /// is arranged, after them. A card whose recipe changed is updated in place.
    ///
    /// When a card has gone (deleted, muted, reported) the gap closes up, so the
    /// limit is applied again to the same order. That moves a card down only if
    /// it is now over the limit for its block.
    mutating func keepShown(_ ranked: [T], releaseHeld: Bool = false) {
        let current = Dictionary(ranked.map { (key($0), $0) }, uniquingKeysWith: { first, _ in first })
        let kept = cards.compactMap { current[key($0)] }
        let shownKeys = Set(kept.map(key))
        let rest = ranked.filter { !shownKeys.contains(key($0)) }
        if kept.count < cards.count {
            (cards, held) = RecipeFeedSpread.arrange(
                kept + rest, author: author, releaseHeld: releaseHeld || rest.isEmpty
            )
        } else {
            (cards, held) = RecipeFeedSpread.arrange(rest, after: kept, author: author, releaseHeld: releaseHeld)
        }
    }
}
