import Foundation
import Network
import Testing
@testable import wisp

/// Issue #294: a relay login is only ever signed by the account that started the
/// request, and never once another account is active. The real pool and publish, against
/// a relay on this machine.
@Suite(.serialized)
@MainActor
struct RelayLoginTests {

    // MARK: A relay that asks for logins

    /// Keeps what each connection sent. `asks`: it wants a login as soon as it gets a
    /// request, and again for every later one.
    private nonisolated final class LoginRelay: @unchecked Sendable {
        struct Frame {
            let connection: Int
            let type: String
            /// The login's or event's author, or the request's id.
            let value: String
        }

        private let listener: NWListener
        private let queue = DispatchQueue(label: "login-relay")
        private let lock = NSLock()
        private var connections: [NWConnection] = []
        private var received: [Frame] = []
        private let asks: Bool

        init(asks: Bool) throws {
            self.asks = asks
            let parameters = NWParameters.tcp
            parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
            parameters.defaultProtocolStack.applicationProtocols.insert(NWProtocolWebSocket.Options(), at: 0)
            listener = try NWListener(using: parameters)
            listener.newConnectionHandler = { [self] connection in
                let number = lock.withLock { connections.append(connection); return connections.count - 1 }
                connection.start(queue: queue)
                receive(on: connection, number)
            }
        }

        var frames: [Frame] { lock.withLock { received } }
        func values(_ type: String) -> [String] { frames.filter { $0.type == type }.map(\.value) }

        func start() async -> String {
            await withCheckedContinuation { done in
                listener.stateUpdateHandler = { [listener] state in
                    if case .ready = state {
                        listener.stateUpdateHandler = nil
                        done.resume(returning: "ws://127.0.0.1:\(listener.port!.rawValue)")
                    }
                }
                listener.start(queue: queue)
            }
        }

        func stop() {
            listener.cancel()
            lock.withLock { connections }.forEach { $0.cancel() }
        }

        /// Asks every connection for a login.
        func ask() { lock.withLock { connections }.forEach { send(#"["AUTH","challenge"]"#, on: $0) } }

        private func receive(on connection: NWConnection, _ number: Int) {
            connection.receiveMessage { [self] data, _, _, error in
                guard error == nil, let data else { return }
                if let frame = try? JSONSerialization.jsonObject(with: data) as? [Any], let type = frame.first as? String,
                   frame.count > 1 {
                    let value = (frame[1] as? [String: Any])?["pubkey"] as? String ?? frame[1] as? String ?? ""
                    lock.withLock { received.append(Frame(connection: number, type: type, value: value)) }
                    if asks, type == "REQ" || type == "EVENT" { send(#"["AUTH","challenge"]"#, on: connection) }
                }
                receive(on: connection, number)
            }
        }

        private func send(_ text: String, on connection: NWConnection) {
            let context = NWConnection.ContentContext(
                identifier: "text", metadata: [NWProtocolWebSocket.Metadata(opcode: .text)]
            )
            connection.send(content: Data(text.utf8), contentContext: context, completion: .idempotent)
        }
    }

    // MARK: Two accounts

    @MainActor
    private final class Accounts {
        let a = Accounts.person(21), b = Accounts.person(22)
        var active: String?
        /// Runs while the signer is being asked.
        var whileSigning: () async -> Void = {}
        private(set) var asked = 0
        var declines = false
        private(set) lazy var logins = RelayLogins(activeAccount: { [unowned self] in active })

        init() { open(a) }

        static func person(_ seed: UInt8) -> Keypair {
            let key = Data(repeating: seed, count: 32)
            return Keypair(privkey: Hex.encode(key), pubkey: (try? Schnorr.xonlyPubkey(privkey32: key)).map(Hex.encode) ?? "")
        }

        /// What a switch does: the active account, then `MainView` setting its login.
        func open(_ keypair: Keypair) {
            active = keypair.pubkey
            logins.login = RelayLogins.Login(pubkey: keypair.pubkey, isApproved: { _ in true }) { [unowned self] url, challenge in
                asked += 1
                await whileSigning()
                if declines { throw CancellationError() }
                return try await Nip42.buildAuthEvent(challenge: challenge, relayUrl: url, keypair: keypair)
            }
        }

        func note(by keypair: Keypair) async throws -> NostrEvent {
            try await Signer.sign(keypair: keypair, kind: 1, tags: [], content: "hello", createdAt: 100)
        }
    }

    private func eventually(_ done: () -> Bool) async -> Bool {
        for _ in 0..<200 {
            if done() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return false
    }

    /// This relay never confirms a save, so each one takes this long. A second was too
    /// short on GitHub's machines, which can hold up the main thread for that long.
    private let saveTimeout: TimeInterval = 5

    /// Long enough for an answer that shouldn't come.
    private func settle() async { try? await Task.sleep(for: .milliseconds(400)) }

    private func withRelay(asks: Bool, _ test: (LoginRelay, String) async throws -> Void) async throws {
        let relay = try LoginRelay(asks: asks)
        let url = await relay.start()
        defer { relay.stop() }
        try await test(relay, url)
    }

    /// The relay repeats one challenge per connection. A new request after a declined login
    /// asks again, but not within 10 seconds of the last time.
    @Test func aDeclinedLogin_isAskedForAgain() async throws {
        try await withRelay(asks: true) { relay, url in
            let accounts = Accounts()
            let pool = RelayConnectionPool(logins: accounts.logins)
            accounts.declines = true
            try await request("first", on: url, for: accounts.a.pubkey, pool)
            #expect(await eventually { accounts.asked == 1 })
            accounts.declines = false
            try await Task.sleep(for: .seconds(10.2))
            try await request("second", on: url, for: accounts.a.pubkey, pool)
            #expect(await eventually { relay.values("AUTH") == [accounts.a.pubkey] })
            #expect(accounts.asked == 2)
        }
    }

    // MARK: Saving

    @Test func aSave_logsInAsItsAuthor_andIsSentAgain() async throws {
        try await withRelay(asks: true) { relay, url in
            let accounts = Accounts()
            let note = try await accounts.note(by: accounts.a)
            _ = await RelayPool.publish(event: note, to: [url], timeout: saveTimeout, logins: accounts.logins)
            #expect(Set(relay.values("AUTH")) == [accounts.a.pubkey])
            #expect(relay.values("EVENT").count == 2)
        }
    }

    /// The relay asks late: the save is A's, and B is active by then.
    @Test func aSaveThatFinishesAfterASwitch_neverLogsInAsTheOther() async throws {
        try await withRelay(asks: false) { relay, url in
            let accounts = Accounts()
            let note = try await accounts.note(by: accounts.a)
            let save = Task { await RelayPool.publish(event: note, to: [url], timeout: 3, logins: accounts.logins) }
            #expect(await eventually { !relay.values("EVENT").isEmpty })
            accounts.open(accounts.b)
            relay.ask()
            _ = await save.value
            #expect(relay.values("AUTH").isEmpty && accounts.asked == 0)
            #expect(relay.values("EVENT") == [accounts.a.pubkey])
        }
    }

    @Test func aSaveThatStartsAfterASwitch_neverLogsInAsTheOther() async throws {
        try await withRelay(asks: true) { relay, url in
            let accounts = Accounts()
            let note = try await accounts.note(by: accounts.a)
            accounts.open(accounts.b)
            _ = await RelayPool.publish(event: note, to: [url], timeout: saveTimeout, logins: accounts.logins)
            #expect(relay.values("EVENT") == [accounts.a.pubkey])
            #expect(relay.values("AUTH").isEmpty)
        }
    }

    @Test func aSignerThatAnswersAfterTheSwitch_isIgnored() async throws {
        try await withRelay(asks: true) { relay, url in
            let accounts = Accounts()
            let note = try await accounts.note(by: accounts.a)
            accounts.whileSigning = { accounts.open(accounts.b) }
            _ = await RelayPool.publish(event: note, to: [url], timeout: saveTimeout, logins: accounts.logins)
            #expect(accounts.asked == 1)
            #expect(relay.values("AUTH").isEmpty)
        }
    }

    /// Between the switch and `MainView` opening, the old login is still set.
    @Test func beforeTheNewAccountHasItsLogin_nobodyLogsIn() async throws {
        try await withRelay(asks: true) { relay, url in
            let accounts = Accounts()
            let mine = try await accounts.note(by: accounts.a), theirs = try await accounts.note(by: accounts.b)
            accounts.active = accounts.b.pubkey
            for note in [mine, theirs] {
                _ = await RelayPool.publish(event: note, to: [url], timeout: 0.5, logins: accounts.logins)
            }
            accounts.active = nil
            _ = await RelayPool.publish(event: mine, to: [url], timeout: 0.5, logins: accounts.logins)
            #expect(relay.values("EVENT").count == 3 && relay.values("AUTH").isEmpty)
        }
    }

    /// Signed with a key made for it, so the relay is only told who sends it when that's
    /// the active account.
    @Test func aGiftWrap_logsInAsItsSender() async throws {
        try await withRelay(asks: true) { relay, url in
            let accounts = Accounts()
            let wrap = try await accounts.note(by: Accounts.person(99))
            func send(_ account: RelayPublishAccount) async {
                _ = await RelayPool.publish(event: wrap, to: [url], timeout: 0.7, account: account, logins: accounts.logins)
            }
            await send(.sender(accounts.a.pubkey))
            #expect(Set(relay.values("AUTH")) == [accounts.a.pubkey])
            let before = relay.values("AUTH").count
            await send(.nobody)
            await send(.author)
            accounts.open(accounts.b)
            await send(.sender(accounts.a.pubkey))
            #expect(relay.values("AUTH").count == before)
        }
    }

    // MARK: Connections that stay open

    private func request(_ id: String, on url: String, for account: String, _ pool: RelayConnectionPool) async throws {
        await pool.register(
            subId: id, relays: [(url: try #require(URL(string: url)), req: #"["REQ","\#(id)",{"kinds":[1]}]"#)],
            account: account, sink: RelaySink(onEvent: { _, _ in })
        )
    }

    @Test func accountsNeverShareAConnection() async throws {
        try await withRelay(asks: true) { relay, url in
            let accounts = Accounts(), pool = RelayConnectionPool(logins: accounts.logins)
            try await request("a1", on: url, for: accounts.a.pubkey, pool)
            try await request("a2", on: url, for: accounts.a.pubkey, pool)
            #expect(await eventually { relay.values("AUTH") == [accounts.a.pubkey] && relay.values("REQ").count >= 4 })
            accounts.open(accounts.b)
            await pool.accountChanged(to: accounts.b.pubkey)
            try await request("b1", on: url, for: accounts.b.pubkey, pool)
            #expect(await eventually { relay.values("AUTH").contains(accounts.b.pubkey) })
            await settle()

            func connections(_ type: String, _ values: [String]) -> Set<Int> {
                Set(relay.frames.filter { $0.type == type && values.contains($0.value) }.map(\.connection))
            }
            let ofA = connections("REQ", ["a1", "a2"]), ofB = connections("REQ", ["b1"])
            #expect(ofA.count == 1 && ofB.count == 1 && ofA.isDisjoint(with: ofB))
            #expect(connections("AUTH", [accounts.a.pubkey]) == ofA)
            #expect(connections("AUTH", [accounts.b.pubkey]) == ofB)
            for id in ["a1", "a2", "b1"] { await pool.deregister(subId: id) }
        }
    }

    @Test func anOpenConnectionAskedAfterTheSwitch_staysLoggedOut() async throws {
        try await withRelay(asks: false) { relay, url in
            let accounts = Accounts(), pool = RelayConnectionPool(logins: accounts.logins)
            try await request("a1", on: url, for: accounts.a.pubkey, pool)
            #expect(await eventually { !relay.values("REQ").isEmpty })
            accounts.open(accounts.b)
            relay.ask()
            await settle()
            #expect(relay.values("AUTH").isEmpty && accounts.asked == 0)
            await pool.deregister(subId: "a1")
        }
    }

    @Test func aSwitch_closesWhatIsNotUsed_andTheRestWhenItEnds() async throws {
        try await withRelay(asks: false) { relay, url in
            let accounts = Accounts(), pool = RelayConnectionPool(logins: accounts.logins)
            try await request("a1", on: url, for: accounts.a.pubkey, pool)
            #expect(await eventually { !relay.values("REQ").isEmpty })
            #expect(await pool.openRelays(subId: "a1") == [url])
            await pool.accountChanged(to: accounts.b.pubkey)
            #expect(await pool.openRelays(subId: "a1") == [url], "A's request may still finish")
            await pool.deregister(subId: "a1")
            #expect(await pool.connectionCount == 0)

            await pool.accountChanged(to: accounts.a.pubkey)
            try await request("a2", on: url, for: accounts.a.pubkey, pool)
            await pool.deregister(subId: "a2")
            #expect(await pool.connectionCount == 1, "kept for this account's next request")
            await pool.accountChanged(to: accounts.b.pubkey)
            #expect(await pool.connectionCount == 0)
        }
    }

    /// Each account still has a request open when the next switch comes.
    @Test func connectionsDontPileUpOverSeveralSwitches() async throws {
        try await withRelay(asks: false) { _, url in
            let accounts = Accounts(), pool = RelayConnectionPool(logins: accounts.logins)
            for (i, account) in [accounts.a, accounts.b, accounts.a, accounts.b, Accounts.person(23)].enumerated() {
                accounts.open(account)
                await pool.accountChanged(to: account.pubkey)
                try await request("r\(i)", on: url, for: account.pubkey, pool)
                if i > 0 { await pool.deregister(subId: "r\(i - 1)") }
                #expect(await pool.connectionCount == 1, "after switch \(i)")
            }
            await pool.deregister(subId: "r4")
        }
    }

    /// Some requests always use the same id, like the one for the mute list.
    @Test func theSameRequestForAnotherAccount_endsTheOldOne() async throws {
        try await withRelay(asks: false) { relay, url in
            let accounts = Accounts(), pool = RelayConnectionPool(logins: accounts.logins)
            try await request("mute", on: url, for: accounts.a.pubkey, pool)
            #expect(await eventually { !relay.values("REQ").isEmpty })
            accounts.open(accounts.b)
            await pool.accountChanged(to: accounts.b.pubkey)
            try await request("mute", on: url, for: accounts.b.pubkey, pool)
            #expect(await pool.connectionCount == 1)
            #expect(await eventually { relay.values("REQ").count == 2 })
            await pool.deregister(subId: "mute")
        }
    }

    // MARK: Who started it

    @Test func work_keepsItsAccountAfterASwitch() async {
        let accounts = Accounts(), logins = accounts.logins
        #expect(logins.requestAccount == accounts.a.pubkey)
        let work = RelayRequest.$account.withValue(accounts.a.pubkey) {
            Task { () -> String? in
                while accounts.active == accounts.a.pubkey { await Task.yield() }
                return logins.requestAccount
            }
        }
        accounts.open(accounts.b)
        #expect(await work.value == accounts.a.pubkey)
        #expect(logins.requestAccount == accounts.b.pubkey)
    }

    @Test func recovery_onlyLogsInWhileItsAccountIsActive() async throws {
        let accounts = Accounts(), logins = accounts.logins
        let signer = LazarusRelayClient.authSigner(for: accounts.a, isActive: { logins.isActive($0) })
        #expect(await signer("wss://nos.lol", "c")?.pubkey == accounts.a.pubkey)
        accounts.open(accounts.b)
        #expect(await signer("wss://nos.lol", "c") == nil)
        // The switch comes while the signer is being asked.
        var checks = 0
        let slow = LazarusRelayClient.authSigner(for: accounts.a, isActive: { _ in checks += 1; return checks == 1 })
        #expect(await slow("wss://nos.lol", "c") == nil && checks == 2)
    }

    // MARK: Switching while the app starts (PR #296 review)

    /// Startup work for two accounts on one relay. Answers for `held` accounts wait.
    @MainActor
    private final class Startup {
        let accounts = Accounts()
        let pool: RelayConnectionPool
        let url: String
        var held: Set<String> = []
        /// Only hold back queries for this kind.
        var heldKind: Int?
        /// What's waiting, and who each query was for and belonged to.
        private(set) var waiting = 0
        private(set) var queries: [(about: String?, account: String?, kinds: [Int])] = []
        /// Every subscription, the notes it asks about, and who was active when it was opened.
        private(set) var subscriptions: [(id: String, notes: [String], active: String?)] = []
        /// Switch to B right after this many more checks pass, so during the wait that follows.
        var checksLeft: Int?
        /// What relays have for A.
        var answers: [NostrEvent] = []

        init(url: String) {
            self.url = url
            pool = RelayConnectionPool(logins: accounts.logins)
        }

        func wait(_ pubkey: String?, _ filter: NostrFilter? = nil) async {
            guard let pubkey, held.contains(pubkey) else { return }
            if let heldKind, filter?.kinds?.contains(heldKind) != true { return }
            waiting += 1
            while held.contains(pubkey) { try? await Task.sleep(for: .milliseconds(5)) }
            waiting -= 1
        }

        /// Everything goes to the test's relay, whichever one was asked for.
        var requests: AccountRequests {
            AccountRequests(
                isActive: { [self] in
                    let active = accounts.logins.isActive($0)
                    if let left = checksLeft {
                        checksLeft = left > 1 ? left - 1 : nil
                        if left == 1 { accounts.open(accounts.b) }
                    }
                    return active
                },
                readRelays: { [self] in await wait($0); return [url] },
                writeRelays: { [self] in await wait($0); return [url] },
                query: { [self] _, filter, _ in
                    let about = filter.authors?.first ?? filter.pTags?.first
                    queries.append((about, RelayRequest.account, filter.kinds ?? []))
                    await wait(about, filter)
                    guard about == accounts.a.pubkey else { return [] }
                    return answers.filter { event in
                        guard filter.kinds?.contains(event.kind) == true else { return false }
                        return filter.authors == nil ? event.tags.contains { $0 == ["p", about ?? ""] } : event.pubkey == about
                    }
                },
                subscribe: { [self] _, filter, id, dedupe in
                    subscriptions.append((id, filter.eTags ?? [], accounts.active))
                    return RelayPool.subscribe(relays: [url], filter: filter, id: id, dedupeBeforeYield: dedupe, pool: pool)
                }
            )
        }

        func switchToB() async {
            accounts.open(accounts.b)
            await pool.accountChanged(to: accounts.b.pubkey)
        }
    }

    /// How a start can be over before its lookups are: the account switched, or it was stopped.
    enum Over: CaseIterable { case switched, stopped }

    @Test func muteList_startedBeforeASwitch_leavesTheNewAccountsOpen() async throws {
        try await withRelay(asks: false) { relay, url in
            let startup = Startup(url: url), a = startup.accounts.a, b = startup.accounts.b
            let mutes = MuteRepository(requests: startup.requests)
            defer { mutes.unbind() }
            startup.held = [a.pubkey]
            mutes.bind(activePubkey: a.pubkey, privkey32: nil)
            mutes.startSync(keypair: a)
            #expect(await eventually { startup.waiting == 1 })

            await startup.switchToB()
            mutes.bind(activePubkey: b.pubkey, privkey32: nil)
            mutes.startSync(keypair: b)
            #expect(await eventually { relay.values("REQ") == ["mute-self-sync"] })
            startup.held = []
            #expect(await eventually { startup.queries.contains { $0.about == a.pubkey } })
            await settle()
            #expect(startup.queries.allSatisfy { $0.about == $0.account }, "A's list is only asked for as A")
            #expect(relay.values("REQ") == ["mute-self-sync"])
            #expect(await startup.pool.openRelays(subId: "mute-self-sync") == [url])
        }
    }

    @Test(arguments: Over.allCases) func messages_startedBefore_dontOpenLate(_ over: Over) async throws {
        try await withRelay(asks: false) { relay, url in
            let startup = Startup(url: url), a = startup.accounts.a, b = startup.accounts.b
            let messages = MessagesViewModel(keypair: a, repo: DmRepository(), requests: startup.requests)
            startup.held = [a.pubkey]
            let start = Task { await messages.start() }
            #expect(await eventually { startup.waiting == 1 })

            let ofB = MessagesViewModel(keypair: b, repo: DmRepository(), requests: startup.requests)
            if over == .stopped {
                messages.stop()
            } else {
                await startup.switchToB()
                await ofB.start()
                #expect(await eventually { relay.values("REQ") == ["dms"] })
            }
            startup.held = []
            await start.value
            await settle()
            #expect(relay.values("REQ") == (over == .stopped ? [] : ["dms"]))
            #expect(await startup.pool.openRelays(subId: "dms") == (over == .stopped ? [] : [url]))
            messages.stop()
            ofB.stop()
        }
    }

    @Test(arguments: [nil] + Over.allCases.map(Optional.some))
    func notifications_startedBefore_dontReopenLate(_ over: Over?) async throws {
        try await withRelay(asks: false) { relay, url in
            let startup = Startup(url: url), a = startup.accounts.a, b = startup.accounts.b
            let pubkeys = [a.pubkey, b.pubkey]
            func forget() {
                for key in ["read_relays", "read_relays_ts", "write_relays"] {
                    for pubkey in pubkeys { UserDefaults.standard.removeObject(forKey: "notif_\(key)_\(pubkey)") }
                }
            }
            forget()
            defer { forget() }
            // A different relay than the ones it starts with, so it opens its requests again.
            startup.answers = [try await Signer.sign(
                keypair: a, kind: 10002, tags: [["r", "wss://relay.example.com"]], content: "", createdAt: 100
            )]
            let ids = { relay.values("REQ").filter { $0 == "notif" }.count }
            let ofA = NotificationsViewModel(keypair: a, repo: NotificationRepository(), requests: startup.requests)
            let ofB = NotificationsViewModel(keypair: b, repo: NotificationRepository(), requests: startup.requests)
            startup.held = [a.pubkey]
            await ofA.start()
            #expect(await eventually { ids() == 1 && startup.waiting > 0 })

            switch over {
            case .stopped: ofA.stop()
            case .switched:
                await startup.switchToB()
                await ofB.start()
                #expect(await eventually { ids() == 2 })
            case nil: break
            }
            let before = ids()
            startup.held = []
            await settle()
            #expect(ids() == (over == nil ? before + 1 : before), "only a running one opens them again")
            #expect(await startup.pool.openRelays(subId: "notif") == (over == .stopped ? [] : [url]))
            ofA.stop()
            ofB.stop()
        }
    }

    /// Without the private message rows: those come from the account signed in on this simulator (#320).
    private func rows(_ store: NotificationRepository) -> [FlatNotificationItem] {
        store.flatItems.filter { $0.kind != .dm }
    }

    /// The store is shared, so what A still gets after a switch would be saved as B's, and B's
    /// requests would list A's notes.
    @Test(arguments: [1, 7]) func notifications_lateAnswers_arentSavedForTheNewAccount(_ kind: Int) async throws {
        try await withRelay(asks: false) { relay, url in
            let startup = Startup(url: url), a = startup.accounts.a, b = startup.accounts.b
            let pubkeys = [a.pubkey, b.pubkey]
            func forget() {
                for key in ["read_relays", "read_relays_ts", "write_relays", "self_eventids", "self_event_ts"] {
                    for pubkey in pubkeys { UserDefaults.standard.removeObject(forKey: "notif_\(key)_\(pubkey)") }
                }
            }
            forget()
            defer { forget() }
            let ofA = try await startup.accounts.note(by: a)
            // Mentions both of them, so B's store would take it from A's answer.
            let mention = try await Signer.sign(
                keypair: Accounts.person(23), kind: 1, tags: [["p", b.pubkey], ["p", a.pubkey]],
                content: "hello both", createdAt: Int(Date().timeIntervalSince1970)
            )
            startup.answers = [ofA, mention]
            // The phone's store outlives a run, so a failed one would fail every run after it.
            let authors = [a.pubkey, b.pubkey, mention.pubkey]
            for author in authors { await EventStore.shared.removeByAuthor(author) }
            // Kind 1 holds back A's own notes, 7 the notifications asked for after them.
            startup.held = [a.pubkey]
            startup.heldKind = kind
            let store = NotificationRepository()
            let forA = NotificationsViewModel(keypair: a, repo: store, requests: startup.requests)
            await forA.start()
            #expect(await eventually { startup.waiting > 0 })
            #expect(store.selfEventIds.contains(ofA.id) == (kind == 7), "only held back for kind 1")

            await startup.switchToB()
            let forB = NotificationsViewModel(keypair: b, repo: store, requests: startup.requests)
            await forB.start()
            let before = relay.values("REQ").count
            let opened = startup.subscriptions.count
            startup.held = []
            await settle()
            #expect(store.selfEventIds.isEmpty && rows(store).isEmpty)
            await forB.refresh()
            #expect(await eventually { relay.values("REQ").count > before })
            await settle()
            // A's request can still reach the relay after the switch, so say whose each one was.
            let whose = startup.subscriptions.enumerated().filter { $0.element.id == "notif-replies-etag" }.map { number, asked in
                let about = asked.notes.contains(ofA.id) ? "A's notes" : "other notes"
                let active = asked.active == a.pubkey ? "A" : "B"
                let when = number < opened ? "before" : "after"
                return "\(about), opened \(when) the count with \(active) active"
            }
            #expect(!relay.values("REQ").dropFirst(before).contains("notif-replies-etag"), "B has no notes to ask about: \(whose)")
            let saved = UserDefaults.standard.stringArray(forKey: "notif_self_eventids_\(b.pubkey)") ?? []
            #expect(saved.isEmpty)
            forA.stop()
            forB.stop()
            for author in authors { await EventStore.shared.removeByAuthor(author) }
        }
    }

    /// These waits read the phone's own store, so no relay answer can be held back. A refresh
    /// checks after A's notes (1), the newest saved one (2), the backfill (3) and the polls (4).
    @Test(arguments: [nil, 1, 3]) func notifications_aSwitchDuringARefresh_stopsIt(_ checks: Int?) async throws {
        try await withRelay(asks: false) { _, url in
            let startup = Startup(url: url), a = startup.accounts.a
            let keys = ["read_relays", "read_relays_ts", "write_relays", "self_eventids", "self_event_ts", "poll_ended_ids"]
                .map { "notif_\($0)_\(a.pubkey)" }
            func forget() { keys.forEach { UserDefaults.standard.removeObject(forKey: $0) } }
            forget()
            defer { forget() }
            await EventStore.shared.removeByAuthor(a.pubkey)
            let store = NotificationRepository()
            let notifications = NotificationsViewModel(keypair: a, repo: store, requests: startup.requests)
            await notifications.start()
            #expect(await eventually { startup.queries.contains { $0.kinds.contains(7) } })
            await settle()
            let before = startup.queries.count
            let poll = try await Signer.sign(
                keypair: a, kind: Nip88.kindPoll, tags: [["endsAt", "200"]], content: "Soup?", createdAt: 100
            )
            await EventStore.shared.persist([poll])

            startup.checksLeft = checks
            await notifications.refresh()
            #expect(startup.checksLeft == nil)
            #expect(startup.queries.dropFirst(before).contains { $0.kinds.contains(7) } == (checks != 1))
            #expect(store.flatItems.contains { $0.kind == .pollEnded } == (checks == nil))
            notifications.stop()
            await EventStore.shared.removeByAuthor(a.pubkey)
        }
    }

    /// What's saved on the phone is read without a relay, so the switch comes before `start`'s
    /// own work gets its turn.
    @Test(arguments: [false, true]) func notifications_savedOnes_arentLoadedAfterASwitch(_ switches: Bool) async throws {
        try await withRelay(asks: false) { _, url in
            let startup = Startup(url: url), a = startup.accounts.a, author = Accounts.person(24)
            let keys = ["read_relays", "read_relays_ts", "write_relays", "self_eventids", "self_event_ts"]
                .map { "notif_\($0)_\(a.pubkey)" }
            func forget() { keys.forEach { UserDefaults.standard.removeObject(forKey: $0) } }
            forget()
            defer { forget() }
            let saved = try await Signer.sign(
                keypair: author, kind: 1, tags: [["p", a.pubkey]], content: "hello A",
                createdAt: Int(Date().timeIntervalSince1970)
            )
            await EventStore.shared.persist([saved])
            let store = NotificationRepository()
            let notifications = NotificationsViewModel(keypair: a, repo: store, requests: startup.requests)
            await notifications.start()
            if switches { startup.accounts.open(startup.accounts.b) }
            await settle()
            #expect(rows(store).isEmpty == switches)
            notifications.stop()
            await EventStore.shared.removeByAuthor(author.pubkey)
        }
    }

    /// What an older version already saved wrongly.
    @Test func notifications_dropAnotherAccountsSavedNotes() async throws {
        try await withRelay(asks: false) { relay, url in
            let startup = Startup(url: url), b = startup.accounts.b
            let theirs = try await startup.accounts.note(by: startup.accounts.a)
            let mine = try await startup.accounts.note(by: b)
            let notStored = String(repeating: "c", count: 64)
            let keys = ["read_relays", "read_relays_ts", "write_relays", "self_eventids", "self_event_ts"]
                .map { "notif_\($0)_\(b.pubkey)" }
            keys.forEach { UserDefaults.standard.removeObject(forKey: $0) }
            UserDefaults.standard.set([theirs.id, mine.id, notStored], forKey: keys[3])
            await EventStore.shared.persist([theirs, mine])
            startup.accounts.open(b)

            let store = NotificationRepository()
            let notifications = NotificationsViewModel(keypair: b, repo: store, requests: startup.requests)
            await notifications.start()
            #expect(await eventually { !store.selfEventIds.contains(theirs.id) })
            #expect(store.selfEventIds == [mine.id, notStored])
            #expect(Set(UserDefaults.standard.stringArray(forKey: keys[3]) ?? []) == [mine.id, notStored])
            #expect(await eventually { relay.values("REQ").filter { $0 == "notif-replies-etag" }.count == 2 },
                    "asks again without it")
            notifications.stop()
            for account in [startup.accounts.a, b] { await EventStore.shared.removeByAuthor(account.pubkey) }
            keys.forEach { UserDefaults.standard.removeObject(forKey: $0) }
        }
    }

    @Test func theExtendedNetwork_isOnlyAskedForAsItsAccount() async throws {
        let startup = Startup(url: "ws://127.0.0.1:1"), a = startup.accounts.a
        let keys = ["follow_pubkeys_\(a.pubkey)", ExtendedNetworkRepository.cacheKey(a.pubkey)]
        UserDefaults.standard.set([startup.accounts.b.pubkey], forKey: keys[0])
        defer { keys.forEach { UserDefaults.standard.removeObject(forKey: $0) } }
        let requests = startup.requests
        let network = ExtendedNetworkRepository(
            readRelays: { await requests.readRelays($0) }, query: { await requests.query($0, $1, $2) }
        )
        await network.bind(activePubkey: a.pubkey)
        startup.held = [a.pubkey]
        let work = Task.detached { await network.recompute() }
        #expect(await eventually { startup.waiting == 1 })
        await startup.switchToB()
        startup.held = []
        await work.value
        #expect(startup.queries.map(\.account) == [a.pubkey])
    }
}
