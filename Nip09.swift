import Foundation

/// NIP-09: event deletion via kind-5.
/// Spec: https://github.com/nostr-protocol/nips/blob/master/09.md
nonisolated enum Nip09 {

    static let kindDeletion: Int = 5

    /// Delete a regular (non-addressable) event by its id.
    static func deletionTagsForEvent(id: String, kind: Int) -> [[String]] {
        [["e", id], ["k", String(kind)]]
    }

    /// Delete an addressable event by its `kind:pubkey:dTag` coordinate.
    static func deletionTagsForAddressable(kind: Int, pubkey: String, dTag: String) -> [[String]] {
        [["a", "\(kind):\(pubkey):\(dTag)"], ["k", String(kind)]]
    }

    // MARK: - Every version of an article

    /// What an edited event keeps from version to version. Nil for one that can't be edited, and
    /// for one with a blank `d`: posts from different apps could share that without being the same.
    static func address(_ event: NostrEvent) -> String? {
        guard Nip18.isAddressable(kind: event.kind),
              let dTag = event.tags.first(where: { $0.count >= 2 && $0[0] == "d" })?[1],
              !dTag.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return "\(event.kind):\(event.pubkey):\(dTag)"
    }

    /// Delete `event`, and all of its versions if it can be edited: by address, and by the ids of
    /// the `known` ones for apps and relays that only look at ids.
    static func deletionTags(for event: NostrEvent, known: [NostrEvent]) -> [[String]] {
        var tags = deletionTagsForEvent(id: event.id, kind: event.kind)
        guard let address = self.address(event) else { return tags }
        tags.insert(["a", address], at: 1)
        var named: Set = [event.id]
        for other in known where named.count < mostVersions && self.address(other) == address && named.insert(other.id).inserted {
            tags.append(["e", other.id])
        }
        return tags
    }

    /// The article's real versions among these, each once.
    static func versions(of event: NostrEvent, in found: [NostrEvent]) -> [NostrEvent] {
        guard let address = self.address(event) else { return [] }
        var seen: Set<String> = []
        return found.filter { self.address($0) == address && !seen.contains($0.id) && $0.hasValidSignature() && seen.insert($0.id).inserted }
    }

    /// Relays refuse very long requests.
    private static let mostVersions = 100

    /// An address only covers versions up to the date of the request, so not one that another
    /// phone dated a little ahead. Relays refuse dates that are much further ahead.
    static func deletionDate(for event: NostrEvent, known: [NostrEvent], now: Int) -> Int {
        guard let address = self.address(event) else { return now }
        let newest = known.filter { self.address($0) == address }.map(\.createdAt).max() ?? 0
        return min(max(now, newest, event.createdAt), now + 300)
    }

    /// The list without versions that a newer one in it replaces. The order stays.
    static func withoutOldVersions(_ events: [NostrEvent]) -> [NostrEvent] {
        var newest: [String: NostrEvent] = [:]
        for event in events {
            guard let address = self.address(event) else { continue }
            // On the same second, the lower id wins (NIP-01).
            if let held = newest[address], (held.createdAt, event.id) >= (event.createdAt, held.id) { continue }
            newest[address] = event
        }
        return events.filter { event in self.address(event).map { newest[$0]?.id == event.id } ?? true }
    }

    // MARK: - Reading deletion requests

    /// Filter for the deletion requests targeting `eventId`.
    ///
    /// `authors` should carry the target event's author when it's known: a
    /// deletion request is only meaningful from the author of the event it
    /// names, so constraining the query keeps a stranger's stray kind-5 out of
    /// the response entirely.
    ///
    /// `NostrFilter` is main-actor isolated like the rest of the request
    /// types, so this is too; a background check awaits it before querying.
    @MainActor
    static func deletionFilter(eventId: String, authors: [String]?) -> NostrFilter {
        var f = NostrFilter()
        f.kinds = [kindDeletion]
        f.eTags = [eventId]
        if let authors, !authors.isEmpty { f.authors = authors }
        f.limit = 8
        return f
    }

    /// The event ids a kind-5 asks to retract. Empty for any other kind, so
    /// callers can feed it arbitrary events without pre-filtering.
    /// The event ids a kind-5 asks to delete, under NIP-09's rules: an `e`
    /// tag with a non-empty id, whose optional author hint (position 3;
    /// position 2 is a relay hint) is absent, empty, or names the kind-5's
    /// own signer. A tag whose hint names someone else is not a deletion of
    /// anything — only the original author may delete — and is skipped, so
    /// callers recording deletion semantics never see it.
    static func deletedEventIds(_ event: NostrEvent) -> [String] {
        guard event.kind == kindDeletion else { return [] }
        return event.tags.compactMap { tag in
            guard tag.count >= 2, tag[0] == "e", !tag[1].isEmpty else { return nil }
            if tag.count >= 4, !tag[3].isEmpty, tag[3] != event.pubkey { return nil }
            return tag[1]
        }
    }
}
