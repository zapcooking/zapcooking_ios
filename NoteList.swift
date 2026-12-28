import Foundation

/// A user-curated list of note ids (NIP-51 kind 30003 "bookmark set").
///
/// Identified by `dTag` within a given `pubkey`. Note ids in `publicNotes` are
/// emitted as plain `["e", id]` tags; `privateNotes` are encrypted with NIP-44
/// (self-conversation key) into `event.content`.
struct NoteList: Codable, Identifiable, Hashable {
    let pubkey: String
    var dTag: String
    var name: String
    var publicNotes: [String]
    var privateNotes: [String]
    var createdAt: Int
    /// nil in a copy saved by an older version of the app.
    var privatePart: ListPrivatePart?

    /// An older version of the app saved a private part it couldn't read as no private entries.
    /// Such a copy has to be compared with the published list before it's changed.
    var mayHaveLostPrivatePart: Bool { privatePart == nil && privateNotes.isEmpty }

    /// The private part is there, and the app can't take entries from it.
    var hasUnreadPrivatePart: Bool { if case .unreadable = privatePart { true } else { false } }

    var id: String { dTag }

    var allNotes: [String] {
        var seen = Set<String>()
        var out: [String] = []
        for n in publicNotes + privateNotes where seen.insert(n).inserted {
            out.append(n)
        }
        return out
    }

    func isPrivate(_ id: String) -> Bool {
        privateNotes.contains(id)
    }
}
