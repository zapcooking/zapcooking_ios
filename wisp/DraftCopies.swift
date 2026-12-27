import Foundation

/// The phone's own copy of each draft. Relays drop a draft 90 days after its
/// last save (`Nip37.wrapperTags`), and this is what's left of it then.
///
/// Kept as the encrypted event the relays have, so nobody reads a draft, or a
/// private reply saved by another app, in the phone's files.
@MainActor
enum DraftCopies {
    nonisolated static func key(_ pubkey: String) -> String { "draft_copies_\(pubkey)" }

    /// By `d` tag.
    static func all(_ pubkey: String) -> [String: NostrEvent] {
        (UserDefaults.standard.dictionary(forKey: key(pubkey)) as? [String: String] ?? [:]).compactMapValues(NostrEvent.fromJSON)
    }

    /// Never replaces a newer version.
    static func keep(_ events: [NostrEvent], _ pubkey: String) {
        var known = all(pubkey)
        let before = known.mapValues(\.id)
        for (dTag, event) in DraftRelays.newest(events + known.values, author: pubkey) where !Nip37.isDeleted(event) {
            known[dTag] = event
        }
        if known.mapValues(\.id) != before { store(known, pubkey) }
    }

    static func remove(_ dTags: [String], _ pubkey: String) {
        let known = all(pubkey), left = known.filter { !dTags.contains($0.key) }
        if left.count != known.count { store(left, pubkey) }
    }

    /// What the relays have, with this phone's copy of a draft they no longer
    /// have, or have an older version of. Only a delete removes a draft: one
    /// that expired there is still here.
    static func adding(_ copies: [String: NostrEvent], to newest: [String: NostrEvent], author: String) -> [String: NostrEvent] {
        newest.merging(copies) { remote, copy in
            if Nip37.isExpired(remote), !Nip37.isDeleted(remote) { return copy }
            return DraftRelays.newest([remote, copy], author: author).values.first ?? remote
        }
    }

    private static func store(_ copies: [String: NostrEvent], _ pubkey: String) {
        guard !copies.isEmpty else { return UserDefaults.standard.removeObject(forKey: key(pubkey)) }
        UserDefaults.standard.set(copies.mapValues { $0.toJSON() }, forKey: key(pubkey))
    }
}
