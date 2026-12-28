import Foundation

/// Sends a post that is already signed to more relays, unchanged: "Broadcast" in a post's menu.
@MainActor
enum PostBroadcaster {
    enum SendError: Error {
        /// It's private. Nothing was sent.
        case privatePost
        /// It's only in the Pantry, and stays there. Nothing was sent.
        case pantryPost
    }

    /// - Returns: the relays that accepted it.
    static func broadcast(_ post: NostrEvent, from me: String) async throws -> [String] {
        guard await !PrivateInteractionStore.shared.isPrivate(post.id) else { throw SendError.privatePost }
        let writes = await RelayListRepository.shared.getWriteRelays(me)
        // Asked last: this is what the relays have shown up to now.
        guard !PantryPosts.shared.holds(post.id) else { throw SendError.pantryPost }
        var set = Set(writes)
        if let board = RelayScoreBoard.load(pubkey: me) {
            for entry in board.scoredRelays.prefix(5) { set.insert(entry.url) }
        }
        if set.isEmpty {
            set = ["wss://relay.primal.net", "wss://nos.lol"]
        }
        return await RelayPool.publish(event: post, to: Array(set), timeout: 8, account: .sender(me))
    }
}
