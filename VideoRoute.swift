import Foundation

/// Navigation route for opening a `VideoView` (NIP-71 addressable video,
/// kinds 34235/34236) from an embedded video card or a repost. `kind` is
/// kept for parity with `ArticleRoute` even though the coordinate already
/// carries it.
struct VideoRoute: Hashable {
    let kind: Int
    /// Hex pubkey of the video author.
    let author: String
    /// NIP-33 `d` tag identifier of the addressable event.
    let dTag: String
    let relayHints: [String]

    init(kind: Int, author: String, dTag: String, relayHints: [String] = []) {
        self.kind = kind
        self.author = author
        self.dTag = dTag
        self.relayHints = relayHints
    }

    /// Route for an event in hand. Nil for everything that isn't an
    /// addressable video with a `d` tag — regular 21/22 posts keep the note
    /// / thread surfaces they already have.
    init?(event: NostrEvent) {
        guard let coordinate = Nip71.coordinate(of: event) else { return nil }
        self.init(kind: coordinate.kind, author: coordinate.pubkey, dTag: coordinate.dTag)
    }
}
