import Foundation

/// Pure rules for "is this engagement on something of mine?", shared by
/// `NotificationRepository` (classification) and `NotificationsViewModel`
/// (which ids to fetch and keep).
nonisolated enum NotificationOwnership {

    /// Notes and NIP-22 comments.
    static let noteKinds: [Int] = [1, 1111]
    /// NIP-88 polls and NIP-69 zap polls.
    static let pollKinds: [Int] = [1068, 6969]
    /// Recipes / articles, pictures, videos, short videos and their
    /// addressable forms.
    static let publishedKinds: [Int] = [30023, 20, 21, 22, 34235, 34236]

    /// NIP-18 reposts: kind 6 wraps a kind-1 note, kind 16 ("generic
    /// repost") wraps anything else — a picture, a video, a recipe. Both tag
    /// the target the same way, so one classifier reads both.
    static let repostKinds: [Int] = [6, 16]

    /// What the notification subscription and backfill ask for by `#p`:
    /// replies and mentions, comments, reposts, reactions, zap receipts.
    /// One list for both, so a kind cannot be classified and never asked for.
    static let pTaggedKinds: [Int] = [1, 1111] + repostKinds + [7, 9735]

    /// Every kind whose id is remembered as one of the user's own events.
    static let ownKinds: Set<Int> = Set(noteKinds + pollKinds + publishedKinds)

    /// How many own event ids are kept. The `#e` subscription slices take
    /// the newest 100 of these; the rest only widen what is recognised.
    static let selfEventCap = 500

    /// The first `a` tag naming an addressable event under `me`:
    /// `<kind>:<me>:<d>`. Such a coordinate is mine by construction — only
    /// my key can publish at it — so it needs no lookup. A coordinate under
    /// any other pubkey is not mine, whatever else the event tags.
    static func coordinate(ownedBy me: String, in tags: [[String]]) -> String? {
        guard !me.isEmpty else { return nil }
        for tag in tags where tag.count >= 2 && tag[0] == "a" {
            let parts = tag[1].split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false)
            guard parts.count == 3, Int(parts[0]) != nil, parts[1] == me else { continue }
            return tag[1]
        }
        return nil
    }

    /// The target author named in an `e` tag's fourth slot
    /// (`["e", id, relay, author]`, as NIP-25 reactions carry it), lowercased.
    /// Nil when the slot is absent or is not a pubkey — a kind-1 NIP-10 tag
    /// holds a `root` / `reply` marker there.
    static func authorHint(of eTag: [String]) -> String? {
        guard eTag.count >= 4, eTag[3].count == 64, eTag[3].allSatisfy(\.isHexDigit) else { return nil }
        return eTag[3].lowercased()
    }

    /// Fold a fetch of the user's own events into the ids already known.
    ///
    /// The result is the union of both, cut to the `cap` most recent by
    /// `createdAt`. It never starts over from the fetch alone: an id learned
    /// at publish time, or by an earlier fetch that reached further back,
    /// stays until newer ids push it past the cap. Ties break on the id so
    /// the cut is the same on every run.
    static func mergeSelfEventIds(before: [String: Int], fetched: [String: Int], cap: Int) -> [String: Int] {
        var merged = before
        for (id, createdAt) in fetched {
            merged[id] = max(createdAt, merged[id] ?? 0)
        }
        guard cap >= 0, merged.count > cap else { return merged }
        let kept = merged
            .sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }
            .prefix(cap)
        return Dictionary(uniqueKeysWithValues: kept.map { ($0.key, $0.value) })
    }
}
