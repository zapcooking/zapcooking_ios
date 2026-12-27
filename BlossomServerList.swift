import Foundation

enum BlossomServerList {
    static let defaultServer = "https://blossom.primal.net"
    static let kindServerList = 10063

    /// Set true while `MediaServersView` is on screen so background `refresh(...)`
    /// calls (e.g. from the composer) don't stomp the user's in-progress edits.
    nonisolated(unsafe) static var editorOpen = false

    /// What the relays say about someone's list.
    enum Answer: Equatable {
        /// The newest one found. It can be empty. `canReplace`: false when none of the person's
        /// own relays answered. Good enough to upload to, but they may have a newer one.
        case list([String], createdAt: Int, canReplace: Bool)
        /// Relays answered, and there is none.
        case noList
        /// Too few answered to say anything.
        case unread
    }

    /// Asks these relays, and says how many answered.
    typealias Ask = @Sendable (_ relays: [String], _ filter: NostrFilter) async -> (events: [NostrEvent], answered: Int)

    static let live: Ask = { relays, filter in
        guard !relays.isEmpty else { return ([], 0) }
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

    /// Where a list is read and published.
    struct Relays: Equatable {
        /// The person's own write relays. Other apps publish the list there.
        var own: [String]
        /// The ones this app has always used: those that most of the people they follow write to.
        var others: [String]
        var all: [String] { own + others }
    }

    typealias Find = (_ pubkey: String) async -> Relays?

    /// Nil when the person's own relays couldn't be looked up.
    static let lookUp: Find = { pubkey in
        Relays(
            await RelayListRepository.shared.lookUpWriteRelays(pubkey),
            top: RelayScoreBoard.load(pubkey: pubkey)?.scoredRelays.prefix(5).map(\.url) ?? []
        )
    }

    /// Look for the newest list. Saves nothing.
    static func read(for pubkey: String, find: Find = lookUp, ask: @escaping Ask = live) async -> Answer {
        guard let relays = await find(pubkey) else { return .unread }
        let filter = NostrFilter(kinds: [kindServerList], authors: [pubkey], limit: 5)
        // Apart, to know how many of each answered.
        async let ownAnswer = ask(relays.own, filter)
        let others = await ask(relays.others, filter)
        let own = await ownAnswer
        let lists = (own.events + others.events).filter { $0.kind == kindServerList && $0.pubkey == pubkey }
        let newest = lists.filter { $0.hasValidSignature() }.max { $0.createdAt < $1.createdAt }
        if let newest {
            return .list(parseServers(newest), createdAt: newest.createdAt, canReplace: relays.own.isEmpty || own.answered > 0)
        }
        // There is something, but it can't be used.
        guard lists.isEmpty else { return .unread }
        // One relay without it says little when most didn't answer, and the others say little
        // about what's on the person's own.
        let answered = own.answered + others.answered
        let enough = answered > 0 && answered * 2 >= relays.all.count && own.answered * 2 >= relays.own.count
        return enough ? .noList : .unread
    }

    /// The list to upload to. The saved one is only replaced by a list from a relay that isn't
    /// older. Cheap to call repeatedly: callers do on the first composer open per session.
    static func refresh(
        for pubkey: String, defaults: UserDefaults = .standard,
        editing: () -> Bool = { editorOpen }, find: Find = lookUp, ask: @escaping Ask = live
    ) async -> [String] {
        guard case .list(let servers, createdAt: let createdAt, canReplace: _) = await read(for: pubkey, find: find, ask: ask),
              isCurrent(createdAt, for: pubkey, defaults: defaults) else { return cached(for: pubkey, defaults: defaults) }
        if !editing() { save(servers: servers, for: pubkey, createdAt: createdAt, defaults: defaults) }
        return servers.isEmpty ? [defaultServer] : servers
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

extension BlossomServerList.Relays {
    /// Nil when the lookup failed. Someone who really has no write relays gets the others.
    init?(_ found: RelayListRepository.WriteRelayLookup, top: [String]) {
        switch found {
        case .found(let own): self.init(own: own, top: top)
        case .noList: self.init(own: [], top: top)
        case .failed: return nil
        }
    }

    init(own: [String], top: [String]) {
        self.own = own
        others = own.isEmpty && top.isEmpty ? ["wss://relay.primal.net", "wss://nos.lol"] : top.filter { !own.contains($0) }
    }
}
