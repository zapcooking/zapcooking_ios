import Foundation

/// Every grocery list relays sent.
nonisolated struct GroceryListsRead {
    /// The newest valid version of each list, by list id.
    var newest: [String: NostrEvent] = [:]
    /// Enough of the cook's relays were read to the end that these are all of them.
    var complete = false
    /// Relays that were still answering when the read ended.
    var answering: Set<String> = []
}

/// What relays have for one list, before a save or a delete.
nonisolated struct GroceryListCheck {
    var newest: NostrEvent?
    /// Date of the cook's newest deletion of it.
    var deletedAt: Int?
    /// Enough of the cook's relays answered, about both.
    var complete = false
    /// The cook's relays that are connected, but went silent.
    var silent: Set<String> = []
}

/// Reads the cook's grocery lists, and their deletions of them.
struct GroceryRelayReader {

    /// From web `ownRecords.ts`.
    enum Paging {
        /// Asked for per page. Relays may send fewer.
        static let size = 500
        /// Far more than anyone should have: stops a relay that ignores `until`.
        static let pages = 100
        /// Addresses per filter when asking for deletions.
        static let addresses = 100
    }

    var transport: RelayReadTransport = .live
    var clock: PlannerClock = .live

    // MARK: - One list

    /// The newest version of one list and the cook's deletions of it, in one request.
    /// Waits for every connected relay: one may hold something the others don't.
    func check(_ listId: String, author: String, relays: PlannerRelays) async -> GroceryListCheck {
        let filters = [
            NostrFilter(kinds: [GroceryEvents.kind], authors: [author], dTags: [GroceryEvents.dTagPrefix + listId]),
            NostrFilter(kinds: [Nip09.kindDeletion], authors: [author],
                        aTags: [GroceryEvents.address(of: listId, author: author)]),
        ]
        func isAbout(_ event: NostrEvent) -> Bool {
            guard event.pubkey == author else { return false }
            return WebText.same(GroceryEvents.listId(of: event), listId)
                || GroceryEvents.deletedLists(in: event, author: author).contains { WebText.same($0, listId) }
        }
        let reads = await RelayReader(transport: transport, clock: clock).read(
            [listId], prefix: "grocery-check", filters: filters, relays: relays, everyRelay: true,
            item: { isAbout($0) ? listId : nil }
        )
        guard let read = reads[listId] else { return GroceryListCheck() }
        let newest: NostrEvent? = read.events.filter { $0.kind == GroceryEvents.kind }
            .reduce(nil) { PlannerLogic.isNewer($1, than: $0) ? $1 : $0 }
        return GroceryListCheck(
            newest: newest,
            deletedAt: read.events.filter { $0.kind == Nip09.kindDeletion }.map(\.createdAt).max(),
            // Without a list, a relay that sent something that isn't genuine may be hiding one.
            complete: read.complete && !(newest == nil && read.sentBad), silent: read.silent
        )
    }

    // MARK: - Deletions

    /// Dates of the cook's newest deletion of each of these lists, by list id. One that
    /// isn't in it may still have been deleted: relays may not have answered.
    func deletions(of listIds: [String], author: String, relays: PlannerRelays) async -> [String: Int] {
        let addresses = listIds.map { GroceryEvents.address(of: $0, author: author) }
        guard !addresses.isEmpty, !(relays.own + relays.extra).isEmpty else { return [:] }
        let filters = stride(from: 0, to: addresses.count, by: Paging.addresses).map { start in
            NostrFilter(kinds: [Nip09.kindDeletion], authors: [author],
                        aTags: Array(addresses[start..<min(start + Paging.addresses, addresses.count)]))
        }
        let reads = await RelayReader(transport: transport, clock: clock).read(
            ["deletions"], prefix: "grocery-del", filters: filters, relays: relays,
            item: { GroceryEvents.deletedLists(in: $0, author: author).isEmpty ? nil : "deletions" }
        )
        var dates: [String: Int] = [:]
        for event in reads["deletions"]?.events ?? [] {
            for id in GroceryEvents.deletedLists(in: event, author: author) {
                dates[id] = max(event.createdAt, dates[id] ?? .min)
            }
        }
        return dates
    }

    // MARK: - All lists

    /// List ids are random, so they can't be asked for by name. This reads all of the
    /// cook's records of this kind, each relay by itself, page by page, back to the
    /// oldest. Relays cap how much they send at once, so one request can miss older
    /// lists. Port of web `readOwnRecords`; the waiting is `RelayReader`'s.
    func readAll(author: String, relays: PlannerRelays) async -> GroceryListsRead {
        let inbox = Inbox()
        let started = clock.now()
        let own = relays.own.map { Pager(url: $0, lastHeard: started) }
        let extra = relays.extra.map { Pager(url: $0, lastHeard: started) }
        let all = own + extra
        for pager in all { await ask(pager, author: author, inbox: inbox) }

        var newest: [String: NostrEvent] = [:]
        var checked: [String: Bool] = [:]
        func isValid(_ event: NostrEvent) -> Bool {
            // Its id has to match what it says, or a changed copy would get the real one's answer.
            guard event.id == NostrEvent.computeId(
                pubkey: event.pubkey, createdAt: event.createdAt, kind: event.kind,
                tags: event.tags, content: event.content
            ) else { return false }
            let key = event.id + event.sig
            if let known = checked[key] { return known }
            let valid = event.hasValidSignature()
            checked[key] = valid
            return valid
        }
        func isSettled() -> Bool {
            PlannerRelays.isComplete(own.map { PlannerRelayRead(url: $0.url, done: $0.done, found: $0.found) })
        }

        var graceEnds: TimeInterval?
        var ownEnded: TimeInterval?

        while !Task.isCancelled {
            var open: Set<String> = []
            for pager in all where pager.pending {
                if await transport.connected(pager.subId).contains(pager.url) { open.insert(pager.url) }
            }
            let now = clock.now()

            for message in inbox.drain() {
                // One from a page that has ended doesn't count.
                guard let pager = all.first(where: { $0.subId == message.subId }), pager.pending, !pager.pageEnded else { continue }
                pager.lastHeard = now
                pager.connected = true
                switch message.kind {
                case .event(let event):
                    guard event.kind == GroceryEvents.kind, event.pubkey == author else {
                        pager.sentBad()
                        continue
                    }
                    pager.page[event.id] = event.createdAt
                    let listId = GroceryEvents.listId(of: event)
                    // The relay pool doesn't check signatures, and checking is slow. Of the
                    // cook's other records, one valid one is enough: it shows the relay stores them.
                    guard listId != nil || !pager.found else { continue }
                    guard isValid(event) else {
                        pager.sentBad()
                        continue
                    }
                    pager.found = true
                    if let listId, PlannerLogic.isNewer(event, than: newest[listId]) { newest[listId] = event }
                case .eose:
                    pager.endPage()
                case .refused:
                    pager.failed = true
                case .login:
                    // Logging in is the relay pool's job. The records may still come.
                    break
                }
            }

            for pager in all where pager.pending && pager.pageEnded {
                await ask(pager, author: author, inbox: inbox)
            }

            for pager in all where pager.pending {
                if open.contains(pager.url), !pager.connected {
                    pager.connected = true
                    pager.lastHeard = now
                }
                if !pager.connected {
                    pager.failed = now - started >= RelayReader.Timing.connect
                } else if now - pager.lastHeard >= RelayReader.Timing.silence {
                    pager.failed = true
                }
            }

            if ownEnded == nil {
                let pending = own.filter(\.pending)
                if pending.isEmpty {
                    ownEnded = now
                } else if let ends = graceEnds {
                    if now >= ends {
                        graceEnds = nil
                        // One may have started sending records since.
                        if isSettled() { ownEnded = now }
                    }
                } else if isSettled() {
                    let waiting = pending.contains(where: \.connected)
                    graceEnds = now + (waiting ? RelayReader.Timing.slowGrace : RelayReader.Timing.downGrace)
                }
            }
            if let ownEnded, now - ownEnded >= RelayReader.Timing.extraGrace || !extra.contains(where: \.pending) { break }

            try? await clock.sleep(RelayReader.Timing.poll)
        }
        for pager in all { await transport.unsubscribe(pager.subId) }

        return GroceryListsRead(
            newest: newest, complete: !Task.isCancelled && isSettled(),
            answering: Set(all.filter { $0.done || ($0.connected && !$0.failed) }.map(\.url))
        )
    }

    private func ask(_ pager: Pager, author: String, inbox: Inbox) async {
        let last = pager.subId
        let subId = "grocery-" + String(UUID().uuidString.prefix(8)).lowercased()
        pager.startPage(subId, at: clock.now())
        let filter = NostrFilter(
            kinds: [GroceryEvents.kind], authors: [author], limit: Paging.size, until: pager.until
        )
        let sink = RelaySink(
            onEvent: { event, _ in inbox.add(subId, .event(event)) },
            onEose: { _ in inbox.add(subId, .eose) },
            onClosed: { _, _ in inbox.add(subId, .refused) },
            onAuth: { _ in inbox.add(subId, .login) }
        )
        await transport.subscribe(subId, [pager.url], [filter], sink)
        // After the new one, so the connection stays open between pages.
        if !last.isEmpty { await transport.unsubscribe(last) }
    }

    /// How far one relay has been read.
    private final class Pager {
        let url: String
        var lastHeard: TimeInterval
        var connected = false
        /// Read all the way back.
        var done = false
        var failed = false
        /// It sent at least one of the cook's records.
        var found = false
        var subId = ""
        /// Dates of the records on this page, by event id.
        var page: [String: Int] = [:]
        /// Events that aren't genuine, or weren't asked for, on all pages.
        private var bad = 0
        private(set) var pageEnded = false
        private(set) var until: Int?
        private var pages = 0
        private var largest = 0
        private var seen: Set<String> = []

        var pending: Bool { !done && !failed }

        init(url: String, lastHeard: TimeInterval) {
            self.url = url
            self.lastHeard = lastHeard
        }

        func startPage(_ subId: String, at now: TimeInterval) {
            self.subId = subId
            page = [:]
            pages += 1
            pageEnded = false
            lastHeard = now
        }

        /// Enough of them, and it has failed: it may be hiding lists.
        func sentBad() {
            bad += 1
            if bad == RelayReader.badEvents { failed = true }
        }

        /// Is that everything, or is there another page?
        func endPage() {
            pageEnded = true
            // A smaller page than the relay is able to send is its last.
            guard let oldest = page.values.min(), oldest > 0, page.count >= largest else {
                done = true
                return
            }
            largest = page.count
            if pages == Paging.pages {
                failed = true
                return
            }
            // Ask for the oldest second again, since a page can end partway through it.
            // When that brings nothing new, move past it.
            until = seen.isSuperset(of: page.keys) ? oldest - 1 : oldest
            seen.formUnion(page.keys)
        }
    }

    /// Collects what relays send, from their own threads.
    private nonisolated final class Inbox: @unchecked Sendable {
        enum Kind { case event(NostrEvent), eose, refused, login }

        private let lock = NSLock()
        private var messages: [(subId: String, kind: Kind)] = []

        func add(_ subId: String, _ kind: Kind) {
            lock.lock(); defer { lock.unlock() }
            messages.append((subId, kind))
        }

        func drain() -> [(subId: String, kind: Kind)] {
            lock.lock(); defer { lock.unlock() }
            defer { messages.removeAll() }
            return messages
        }
    }
}
