import Foundation

enum BlossomServerList {
    static let defaultServer = "https://blossom.primal.net"
    static let kindServerList = 10063

    /// Set true while `MediaServersView` is on screen so background `refresh(...)`
    /// calls (e.g. from the composer) don't stomp the user's in-progress edits.
    nonisolated(unsafe) static var editorOpen = false

    /// What the relays say about someone's list.
    enum Answer: Equatable {
        /// The newest one found. It can be empty.
        case list([String], createdAt: Int)
        /// Relays answered, and there is none.
        case noList
        /// Too few answered to say anything.
        case unread
    }

    /// Asks these relays, and says how many answered.
    typealias Ask = (_ relays: [String], _ filter: NostrFilter) async -> (events: [NostrEvent], answered: Int)

    static let live: Ask = { relays, filter in
        // All of them: the list may be on one only.
        let found = await RelayPool.queryDetailed(relays: relays, filter: filter, timeout: 6, waitForAllRelays: true, eachRelayOnce: true)
        return (found.events, found.relaysResponded)
    }

    /// The saved list, or the default server when nothing is saved.
    static func cached(for pubkey: String, defaults: UserDefaults = .standard) -> [String] {
        let stored = defaults.stringArray(forKey: storageKey(pubkey)) ?? []
        return stored.isEmpty ? [defaultServer] : stored
    }

    /// Save a list that the person chose. `createdAt` is its event's date, or now for a change
    /// that isn't published yet: an older list from a relay doesn't replace it. An empty one
    /// means the default server, which is never saved as if it was chosen.
    static func save(servers: [String], for pubkey: String, createdAt: Int = NostrClock.now(), defaults: UserDefaults = .standard) {
        if servers.isEmpty {
            defaults.removeObject(forKey: storageKey(pubkey))
        } else {
            defaults.set(servers, forKey: storageKey(pubkey))
        }
        defaults.set(createdAt, forKey: dateKey(pubkey))
    }

    /// Whether a list with this date is at least as new as the saved one. Lists saved by older
    /// versions of the app have no date, so any list from a relay replaces them.
    static func isCurrent(_ createdAt: Int, for pubkey: String, defaults: UserDefaults = .standard) -> Bool {
        createdAt >= defaults.integer(forKey: dateKey(pubkey))
    }

    /// Look for the newest list. Saves nothing.
    static func read(for pubkey: String, relays: [String]? = nil, ask: Ask = live) async -> Answer {
        let relays = relays ?? self.relays(for: pubkey)
        let found = await ask(relays, NostrFilter(kinds: [kindServerList], authors: [pubkey], limit: 5))
        let newest = found.events
            .filter { $0.kind == kindServerList && $0.pubkey == pubkey }
            .max { $0.createdAt < $1.createdAt }
        if let newest { return .list(parseServers(newest), createdAt: newest.createdAt) }
        // One relay without it says little when most didn't answer.
        return found.answered > 0 && found.answered * 2 >= relays.count ? .noList : .unread
    }

    /// The list to upload to. The saved one is only replaced by a list from a relay that isn't
    /// older. Cheap to call repeatedly: callers do on the first composer open per session.
    static func refresh(
        for pubkey: String, relays: [String]? = nil, defaults: UserDefaults = .standard,
        editing: () -> Bool = { editorOpen }, ask: Ask = live
    ) async -> [String] {
        guard case .list(let servers, let createdAt) = await read(for: pubkey, relays: relays, ask: ask),
              isCurrent(createdAt, for: pubkey, defaults: defaults) else { return cached(for: pubkey, defaults: defaults) }
        if !editing() { save(servers: servers, for: pubkey, createdAt: createdAt, defaults: defaults) }
        return servers.isEmpty ? [defaultServer] : servers
    }

    /// Where the list is read and published.
    static func relays(for pubkey: String) -> [String] {
        let top = RelayScoreBoard.load(pubkey: pubkey)?.scoredRelays.prefix(5).map(\.url) ?? []
        return top.isEmpty ? ["wss://relay.primal.net", "wss://nos.lol"] : top
    }

    private static func parseServers(_ event: NostrEvent) -> [String] {
        var out: [String] = []
        for tag in event.tags where tag.count >= 2 && tag[0] == "server" {
            let url = tag[1]
            if !url.isEmpty, !out.contains(url) { out.append(url) }
        }
        return out
    }

    private static func storageKey(_ pubkey: String) -> String {
        "blossom_servers_\(pubkey)"
    }

    private static func dateKey(_ pubkey: String) -> String {
        "blossom_servers_date_\(pubkey)"
    }
}
