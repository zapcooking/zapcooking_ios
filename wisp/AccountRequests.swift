import Foundation

/// How an account's startup work and saved lists ask relays. It waits on one lookup before the next
/// request, and the account can switch meanwhile. Tests hold an answer back to do that.
@MainActor
struct AccountRequests {
    /// Check again after every wait, before opening a request that stays open. Those use
    /// the same id for every account, so a late one would also end the new account's.
    var isActive: @MainActor (_ pubkey: String) -> Bool = { RelayLogins.shared.isActive($0) }
    var readRelays: @MainActor (_ pubkey: String) async -> [String] = { await RelayListRepository.shared.getReadRelays($0) }
    var writeRelays: @MainActor (_ pubkey: String) async -> [String] = { await RelayListRepository.shared.getWriteRelays($0) }
    var query: @MainActor (_ relays: [String], _ filter: NostrFilter, _ timeout: TimeInterval) async -> [NostrEvent] = {
        await RelayPool.query(relays: $0, filter: $1, timeout: $2)
    }
    /// Waits for every relay, and says how many answered: none means we can't tell.
    var queryAll: @MainActor (
        _ relays: [String], _ filter: NostrFilter, _ timeout: TimeInterval
    ) async -> (events: [NostrEvent], relaysResponded: Int) = {
        await RelayPool.queryDetailed(relays: $0, filter: $1, timeout: $2, waitForAllRelays: true)
    }
    /// Returns the relays it was sent to.
    var publish: @MainActor (_ event: NostrEvent, _ relays: [String], _ timeout: TimeInterval) async -> [String] = {
        await RelayPool.publish(event: $0, to: $1, timeout: $2)
    }
    /// Opens a request that stays open.
    var subscribe: @MainActor (
        _ relays: [String], _ filter: NostrFilter, _ id: String, _ dedupeBeforeYield: Bool
    ) -> RelaySubscription = {
        RelayPool.subscribe(relays: $0, filter: $1, id: $2, dedupeBeforeYield: $3)
    }
}
