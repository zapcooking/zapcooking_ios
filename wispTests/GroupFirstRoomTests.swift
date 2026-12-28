import Foundation
import Testing
@testable import wisp

/// Issues #347 and #355: room changes and messages must wait for the login.
/// Issues #350 and #394: what an account started must leave the next account's connection alone.
/// Issue #397: a connection closes when no room needs it.
/// Nothing here goes online.
@Suite @MainActor struct GroupFirstRoomTests {
    private let relay = "wss://fake.relay.test"
    private let group = "test-group"

    /// Answers like Pantry: a login is asked for only when a read needs one, never by a refused write.
    nonisolated private final class Pantry: @unchecked Sendable {
        private let lock = NSLock()
        private var loggedIn: Set<ObjectIdentifier> = []
        private var writes: [String] = []
        let publicRoom: Bool
        let acceptsLogin: Bool
        /// How long the login takes.
        let loginTime: TimeInterval
        /// How long a read waits for its answer.
        let readTime: TimeInterval
        /// Logins wait for `answerLogins()`.
        private var holdsLogins: Bool

        init(publicRoom: Bool = true, acceptsLogin: Bool = true, loginTime: TimeInterval = 0, readTime: TimeInterval = 0,
             holdsLogins: Bool = false) {
            self.holdsLogins = holdsLogins
            self.readTime = readTime
            self.loginTime = loginTime
            self.publicRoom = publicRoom
            self.acceptsLogin = acceptsLogin
        }

        /// The kinds Pantry lets anyone read in a public room. Reactions (7) aren't among them.
        private static func isRoomKind(_ kind: Int) -> Bool {
            [9, 10, 11, 9021, 9022].contains(kind) || (9000...9009).contains(kind) || (39000...39009).contains(kind)
        }

        /// The kind of each event and whether it was accepted.
        var log: [String] { lock.withLock { writes } }

        func answerLogins() { lock.withLock { holdsLogins = false } }

        func answer(_ socket: FakeGroupSocket, _ text: String) {
            guard let frame = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [Any],
                  let type = frame.first as? String else { return }
            let isIn = lock.withLock { loggedIn.contains(ObjectIdentifier(socket)) }
            if type == "AUTH", let id = (frame[1] as? [String: Any])?["id"] as? String {
                Task {
                    if loginTime > 0 { try? await Task.sleep(for: .seconds(loginTime)) }
                    while lock.withLock({ holdsLogins }) { try? await Task.sleep(for: .milliseconds(5)) }
                    if acceptsLogin { lock.withLock { _ = loggedIn.insert(ObjectIdentifier(socket)) } }
                    socket.feed("[\"OK\",\"\(id)\",\(acceptsLogin),\"\"]")
                }
            } else if type == "REQ", let subId = frame[1] as? String, let filter = frame[2] as? [String: Any] {
                let kinds = filter["kinds"] as? [Int] ?? []
                let open = kinds.allSatisfy { (39000...39009).contains($0) } || (filter["#h"] != nil && publicRoom && kinds.contains(where: Self.isRoomKind))
                Task {
                    if readTime > 0 { try? await Task.sleep(for: .seconds(readTime)) }
                    if open || isIn {
                        socket.feed("[\"EOSE\",\"\(subId)\"]")
                    } else {
                        socket.feed("[\"AUTH\",\"challenge\"]")
                        socket.feed("[\"CLOSED\",\"\(subId)\",\"auth-required: please authenticate\"]")
                    }
                }
            } else if type == "EVENT", let event = frame[1] as? [String: Any],
                      let id = event["id"] as? String, let kind = event["kind"] as? Int {
                lock.withLock { writes.append("\(kind) \(isIn)") }
                let why = isIn ? "" : "restricted: kind \(kind) requires authentication on this relay"
                socket.feed("[\"OK\",\"\(id)\",\(isIn),\"\(why)\"]")
            }
        }
    }

    private func makeRooms(_ transport: FakeGroupTransport) throws -> (GroupListViewModel, GroupRelayPool, Keypair) {
        let priv = Schnorr.randomPrivkey()
        let keypair = Keypair(privkey: Hex.encode(priv), pubkey: Hex.encode(try Schnorr.xonlyPubkey(privkey32: priv)))
        let pool = GroupRelayPool(transport: transport)
        return (GroupListViewModel(keypair: keypair, pool: pool, sendList: { _, _ in }), pool, keypair)
    }

    private func makeRooms(_ pantry: Pantry) throws -> (GroupListViewModel, GroupRelayPool, Keypair) {
        try makeRooms(FakeGroupTransport(answer: { pantry.answer($0, $1) }))
    }

    private func tearDown(_ rooms: GroupListViewModel, _ pool: GroupRelayPool) async {
        for room in rooms.repository.joinedGroups {
            rooms.repository.removeGroup(relayUrl: room.relayUrl, groupId: room.groupId)
        }
        await pool.shutdownAll()
    }

    private func worked<T, E>(_ result: Result<T, E>) -> Bool {
        if case .success = result { return true }
        return false
    }

    /// Without a code, and by an invite link to a private room.
    @Test(arguments: [true, false]) func theFirstJoin_waitsForTheLogin(publicRoom: Bool) async throws {
        let pantry = Pantry(publicRoom: publicRoom)
        let (rooms, pool, _) = try makeRooms(pantry)

        let result = publicRoom
            ? await rooms.joinGroup(relayUrl: relay, groupId: group)
            : await rooms.joinGroup(inviteLink: "\(relay)'\(group)?code=invite")

        #expect(worked(result))
        #expect(pantry.log == ["9021 true"])
        #expect(rooms.repository.getRoom(relayUrl: relay, groupId: group) != nil)
        await tearDown(rooms, pool)
    }

    @Test func theFirstNewRoom_waitsForTheLogin() async throws {
        let pantry = Pantry()
        let (rooms, pool, _) = try makeRooms(pantry)

        let result = await rooms.createGroup(relayUrl: relay, groupId: Nip29.generateGroupId(), name: "New room")

        #expect(worked(result))
        #expect(pantry.log == ["9007 true", "9002 true"])
        #expect(rooms.repository.joinedGroups.count == 1)
        await tearDown(rooms, pool)
    }

    /// The room's reactions bring up the login, but a change right after connecting is faster.
    @Test func leavingAPublicRoom_waitsForTheLogin() async throws {
        let pantry = Pantry(loginTime: 0.2, readTime: 0.2)
        let (rooms, pool, _) = try makeRooms(pantry)
        await rooms.silentJoin(relayUrl: relay, groupId: group)

        #expect(worked(await rooms.leaveGroup(relayUrl: relay, groupId: group)))

        #expect(pantry.log == ["9022 true"])
        await tearDown(rooms, pool)
    }

    /// Runs `body` with a public room this account is already in, right after connecting.
    private func withRoom(_ pantry: Pantry, _ body: (GroupRoomViewModel) async throws -> Void) async throws {
        let (rooms, pool, keypair) = try makeRooms(pantry)
        await rooms.silentJoin(relayUrl: relay, groupId: group)
        let model = GroupRoomViewModel(keypair: keypair, relayUrl: relay, groupId: group,
                                       repository: rooms.repository, pool: pool)
        model.messageText = "Dinner at seven"
        try await body(model)
        await tearDown(rooms, pool)
    }

    private func message(_ id: String) -> GroupMessage {
        GroupMessage(id: id, senderPubkey: "someone", content: "Dinner?", createdAt: 1, replyToId: nil, emojiTags: [:])
    }

    /// Issue #355.
    @Test func aMessageRightAfterConnecting_waitsForTheLogin() async throws {
        let pantry = Pantry(loginTime: 0.2, readTime: 0.2)
        try await withRoom(pantry) { model in
            model.setReplyTarget(message("first"))

            await model.sendMessage()

            #expect(pantry.log == ["9 true"])
            #expect(model.sendError == nil && !model.isSending)
            #expect(model.messageText.isEmpty && model.replyTarget == nil)
            #expect(model.room?.messages.map(\.content) == ["Dinner at seven"])
            #expect(model.room?.messages.first?.replyToId == "first")
        }
    }

    /// Issue #396.
    @Test func aReactionRightAfterConnecting_waitsForTheLogin() async throws {
        let pantry = Pantry(loginTime: 0.2, readTime: 0.2)
        try await withRoom(pantry) { model in
            model.repository.addMessage(message("first"), relayUrl: relay, groupId: group)

            await model.sendReaction(messageId: "first", targetPubkey: "someone", emoji: "+")

            #expect(pantry.log == ["7 true"])
            #expect(model.room?.messages.first?.reactions == ["+": [model.keypair.pubkey]])
        }
    }

    @Test func whatIsTypedOrChosenDuringTheLogin_stays() async throws {
        let pantry = Pantry(holdsLogins: true)
        try await withRoom(pantry) { model in
            model.setReplyTarget(message("first"))
            let sending = Task { await model.sendMessage() }
            let deadline = Date().addingTimeInterval(8)
            while Date() < deadline, !model.isSending { try await Task.sleep(for: .milliseconds(5)) }
            #expect(model.isSending && pantry.log.isEmpty)

            model.messageText = "Bring salad"
            model.setReplyTarget(message("second"))
            pantry.answerLogins()
            await sending.value

            #expect(pantry.log == ["9 true"])
            #expect(model.room?.messages.map(\.content) == ["Dinner at seven"])
            #expect(model.room?.messages.first?.replyToId == "first")
            #expect(model.messageText == "Bring salad")
            #expect(model.replyTarget?.id == "second")
        }
    }

    @Test func aMessageRefusedAfterTheLogin_staysInTheBoxWithTheReason() async throws {
        let pantry = Pantry(acceptsLogin: false)
        try await withRoom(pantry) { model in
            model.setReplyTarget(message("first"))

            await model.sendMessage()

            #expect(pantry.log == ["9 false"])
            #expect(model.sendError == "restricted: kind 9 requires authentication on this relay")
            #expect(model.messageText == "Dinner at seven")
            #expect(model.replyTarget?.id == "first")
            #expect(model.room?.messages.isEmpty == true && !model.isSending)
        }
    }

    /// Once logged in, a message goes out without another request to the relay.
    @Test func aMessageAfterTheLogin_asksForNothingMore() async throws {
        let pantry = Pantry()
        let transport = FakeGroupTransport(answer: { pantry.answer($0, $1) })
        let (rooms, pool, keypair) = try makeRooms(transport)
        await rooms.silentJoin(relayUrl: relay, groupId: group)
        let model = GroupRoomViewModel(keypair: keypair, relayUrl: relay, groupId: group,
                                       repository: rooms.repository, pool: pool)
        func requests() throws -> Int { try #require(transport.latest).sent.filter { $0.hasPrefix("[\"REQ\",\"grp-login-") }.count }
        model.messageText = "One"
        await model.sendMessage()
        #expect(await pool.authState(relayUrl: relay) == .authenticated)
        let before = try requests()

        model.messageText = "Two"
        await model.sendMessage()

        #expect(pantry.log == ["9 true", "9 true"])
        #expect(try requests() == before)
        await tearDown(rooms, pool)
    }

    @Test func aRefusedLogin_showsTheRelaysAnswer() async throws {
        let pantry = Pantry(acceptsLogin: false)
        let (rooms, pool, _) = try makeRooms(pantry)

        let result = await rooms.joinGroup(relayUrl: relay, groupId: group)

        guard case .failure(.rejected(let why)) = result else { Issue.record("\(result)"); return }
        #expect(why.contains("requires authentication"))
        #expect(pantry.log == ["9021 false"])
        await tearDown(rooms, pool)
    }

    /// With a signer app, the member may take longer than the wait.
    @Test func aSlowLogin_isWaitedFor() async throws {
        let pantry = Pantry(loginTime: 1)
        let (_, pool, keypair) = try makeRooms(pantry)
        await pool.ensureRelay(relay, keypair: keypair)

        let result = await pool.publishWithAuthRetry(try await change(keypair), to: relay, loginWaitSeconds: 0.1, authWaitSeconds: 0.1)

        #expect(result == .ok)
        #expect(pantry.log == ["9021 true"])
        await pool.shutdownAll()
    }

    private func eventsSent(_ transport: FakeGroupTransport) -> Int {
        transport.opened.flatMap(\.sent).filter { $0.hasPrefix("[\"EVENT\"") }.count
    }

    @Test func anAccountSwitchDuringTheLogin_keepsTheOldAccountsJoinOffTheNewConnection() async throws {
        let pantry = Pantry(holdsLogins: true)
        let transport = FakeGroupTransport(answer: { pantry.answer($0, $1) })
        let (rooms, pool, _) = try makeRooms(transport)
        let (_, _, second) = try makeRooms(transport)
        let joining = Task { await rooms.joinGroup(relayUrl: relay, groupId: group) }
        let deadline = Date().addingTimeInterval(8)
        while Date() < deadline, transport.latest?.sentAuthEventId == nil { try await Task.sleep(for: .milliseconds(10)) }

        // The new account connects before the old one's connections are closed.
        await pool.ensureRelay(relay, keypair: second)
        pantry.answerLogins()

        guard case .failure(.network) = await joining.value else { Issue.record("The join didn't end"); return }
        #expect(transport.opened.count == 2)
        #expect(eventsSent(transport) == 0)
        await pool.shutdownAll()
    }

    /// Every try goes through `publish`, also the second one after "auth-required:".
    @Test func anotherAccountsEvent_isNeverSent() async throws {
        let transport = FakeGroupTransport()
        let (_, pool, first) = try makeRooms(transport)
        let (_, _, second) = try makeRooms(transport)
        await pool.ensureRelay(relay, keypair: second)

        #expect(await pool.publish(try await change(first), to: relay, timeout: 0.2) == .network)

        #expect(eventsSent(transport) == 0)
        await pool.shutdownAll()
    }

    private func isClosed(_ socket: FakeGroupSocket, _ kind: String) -> Bool {
        socket.sent.contains { $0.hasPrefix("[\"CLOSE\",\"grp-\(kind)-") }
    }

    /// Runs `body` with two accounts on one relay. The second has a room there and connects while
    /// the first one's `action` waits for its login. Then the second one's connection must still work.
    private func switchAccounts(during action: @escaping (GroupListViewModel) async -> Bool,
                                firstIsInTheRoom: Bool = false) async throws {
        let pantry = Pantry(holdsLogins: true)
        let transport = FakeGroupTransport(answer: { pantry.answer($0, $1) })
        let (firstRooms, pool, _) = try makeRooms(transport)
        let secondKeypair = try makeRooms(transport).2
        let secondRooms = GroupListViewModel(keypair: secondKeypair, pool: pool, sendList: { _, _ in })
        if firstIsInTheRoom { await firstRooms.silentJoin(relayUrl: relay, groupId: group) }
        let running = Task { await action(firstRooms) }
        await eventually { transport.latest?.sentAuthEventId != nil }

        await secondRooms.silentJoin(relayUrl: relay, groupId: group)
        pantry.answerLogins()
        #expect(await running.value == false, "the first account's action must fail")

        #expect(transport.opened.count == 2)
        let socket = try #require(transport.latest)
        await eventually { await pool.authState(relayUrl: relay) == .authenticated }
        #expect(await pool.authState(relayUrl: relay) == .authenticated)
        #expect(!socket.cancelled)
        for kind in ["msg", "meta", "admins", "members", "react"] { #expect(!isClosed(socket, kind), "\(kind)") }

        try await expectNews(on: socket, reaches: secondRooms)
        await tearDown(firstRooms, pool)
        await tearDown(secondRooms, pool)
    }

    /// Each wait has its own time: on a busy Mac one long wait must not use up the next one's.
    private func eventually(_ condition: () async -> Bool) async {
        let deadline = Date().addingTimeInterval(8)
        while Date() < deadline, await !condition() { try? await Task.sleep(for: .milliseconds(10)) }
    }

    /// News from the relay still reaches the room.
    private func expectNews(on socket: FakeGroupSocket, reaches rooms: GroupListViewModel) async throws {
        let sender = try makeRooms(FakeGroupTransport()).2
        let event = try await Signer.sign(keypair: sender, kind: Nip29.kindGroupMetadata,
                                          tags: [["d", group], ["name", "Still here"]], content: "")
        socket.feed("[\"EVENT\",\"grp-meta-\(group)\",\(event.toJSON())]")
        func name() -> String? { rooms.repository.getRoom(relayUrl: relay, groupId: group)?.metadata?.name }
        await eventually { name() == "Still here" }
        #expect(name() == "Still here")
    }

    private func requests(_ socket: FakeGroupSocket, _ kind: String) -> Int { socket.reqCount(subId: "grp-\(kind)-\(group)") }

    /// After a join, the app asks for the room again two seconds later.
    @Test func aSwitchRightAfterAJoin_leavesTheNextAccountsConnectionOpen() async throws {
        let pantry = Pantry()
        let transport = FakeGroupTransport(answer: { pantry.answer($0, $1) })
        let (firstRooms, pool, _) = try makeRooms(transport)
        let secondRooms = GroupListViewModel(keypair: try makeRooms(transport).2, pool: pool, sendList: { _, _ in })
        let joining = Task { await firstRooms.joinGroup(relayUrl: relay, groupId: group) }
        await eventually { firstRooms.repository.getRoom(relayUrl: relay, groupId: group) != nil }

        await secondRooms.silentJoin(relayUrl: relay, groupId: group)
        #expect(worked(await joining.value))
        try await Task.sleep(for: .milliseconds(200))

        #expect(transport.opened.count == 2)
        let socket = try #require(transport.latest)
        #expect(!socket.cancelled)
        for kind in ["msg", "meta", "admins", "members", "react"] { #expect(!isClosed(socket, kind), "\(kind)") }
        try await expectNews(on: socket, reaches: secondRooms)
        await tearDown(firstRooms, pool)
        await tearDown(secondRooms, pool)
    }

    /// The old account's screens go away after the new account has connected.
    @Test func whatAStoppedAccountStillDoes_leavesTheNextAccountsConnectionOpen() async throws {
        let pantry = Pantry()
        let transport = FakeGroupTransport(answer: { pantry.answer($0, $1) })
        let (firstRooms, pool, _) = try makeRooms(transport)
        let secondRooms = GroupListViewModel(keypair: try makeRooms(transport).2, pool: pool, sendList: { _, _ in })
        await firstRooms.silentJoin(relayUrl: relay, groupId: "other-group")
        await secondRooms.silentJoin(relayUrl: relay, groupId: group)

        firstRooms.stop()
        // A room from its list on the relays, which took a while.
        await firstRooms.silentJoin(relayUrl: relay, groupId: group)
        try await Task.sleep(for: .milliseconds(200))

        #expect(transport.opened.count == 2)
        let socket = try #require(transport.latest)
        #expect(!socket.cancelled)
        try await expectNews(on: socket, reaches: secondRooms)
        await tearDown(firstRooms, pool)
        await tearDown(secondRooms, pool)
    }

    @Test func aJoinedRoom_isAskedForAgainOnTheSameConnection() async throws {
        let pantry = Pantry()
        let transport = FakeGroupTransport(answer: { pantry.answer($0, $1) })
        let (rooms, pool, _) = try makeRooms(transport)

        #expect(worked(await rooms.joinGroup(relayUrl: relay, groupId: group)))

        let socket = try #require(transport.latest)
        await eventually { requests(socket, "msg") >= 2 }
        #expect(requests(socket, "msg") == 2)
        #expect(transport.opened.count == 1 && !socket.cancelled)
        // The end of the first request must not end the second one, which has the same name.
        try await Task.sleep(for: .milliseconds(200))
        try await expectNews(on: socket, reaches: rooms)
        await tearDown(rooms, pool)
    }

    /// The end of the first request arrives after the second one, with the same name, has started.
    @Test func theLateEndOfARequest_leavesTheNextOneWithItsNameOpen() async throws {
        let transport = FakeGroupTransport()
        let (_, pool, keypair) = try makeRooms(transport)
        await pool.ensureRelay(relay, keypair: keypair)
        let filter = NostrFilter(kinds: [Nip29.kindGroupMetadata])
        let event = try await Signer.sign(keypair: keypair, kind: Nip29.kindGroupMetadata, tags: [["d", group]], content: "")
        let news = "[\"EVENT\",\"same\",\(event.toJSON())]"
        let first = await pool.subscribe(relayUrl: relay, filter: filter, subId: "same")
        let socket = try #require(transport.latest)
        let (heard, hears) = AsyncStream<Void>.makeStream()
        let firstReader = Task { for await _ in first { hears.yield() } }
        socket.feed(news)
        for await _ in heard { break }
        try await Task.sleep(for: .milliseconds(100)) // it waits for the next one now

        let second = await pool.replace(firstReader, relayUrl: relay, filter: filter, subId: "same", ownedBy: keypair.pubkey)
        await firstReader.value
        try await Task.sleep(for: .milliseconds(200))

        #expect(socket.reqCount(subId: "same") == 2)
        #expect(socket.sent.filter { $0 == "[\"CLOSE\",\"same\"]" }.count == 1)
        socket.feed(news)
        let reader = Task { for await case .event(let got) in second { return got.id }; return "" }
        #expect(await reader.value == event.id)
        await pool.shutdownAll()
    }

    @Test func aRoomLeftRightAfterTheJoin_isNotAskedForAgain() async throws {
        let pantry = Pantry()
        let transport = FakeGroupTransport(answer: { pantry.answer($0, $1) })
        let (rooms, pool, _) = try makeRooms(transport)
        await rooms.silentJoin(relayUrl: relay, groupId: "other-group")
        let joining = Task { await rooms.joinGroup(relayUrl: relay, groupId: group) }
        let socket = try #require(transport.latest)
        await eventually { requests(socket, "msg") == 1 }

        await rooms.removeFromList(relayUrl: relay, groupId: group)
        _ = await joining.value
        try await Task.sleep(for: .milliseconds(200))

        #expect(requests(socket, "msg") == 1)
        #expect(transport.opened.count == 1 && !socket.cancelled)
        await tearDown(rooms, pool)
    }

    @Test func theConnection_closesWithTheLastRoomOnTheRelay() async throws {
        let transport = FakeGroupTransport()
        let (rooms, pool, _) = try makeRooms(transport)
        await rooms.silentJoin(relayUrl: relay, groupId: group)
        await rooms.silentJoin(relayUrl: relay, groupId: "other-group")
        let socket = try #require(transport.latest)

        await rooms.removeFromList(relayUrl: relay, groupId: group)
        #expect(!socket.cancelled)
        await rooms.removeFromList(relayUrl: relay, groupId: "other-group")

        #expect(socket.cancelled && transport.opened.count == 1)
        #expect(await pool.authState(relayUrl: relay) == nil)
    }

    /// The new room isn't on the list yet while its join waits.
    @Test func leavingTheOnlyRoom_keepsTheConnectionForAJoin() async throws {
        let pantry = Pantry(holdsLogins: true)
        let transport = FakeGroupTransport(answer: { pantry.answer($0, $1) })
        let (rooms, pool, _) = try makeRooms(transport)
        await rooms.silentJoin(relayUrl: relay, groupId: "other-group")
        let joining = Task { await rooms.joinGroup(relayUrl: relay, groupId: group) }
        let socket = try #require(transport.latest)
        await eventually { socket.sent.contains { $0.hasPrefix("[\"REQ\",\"grp-login-") } && socket.sentAuthEventId != nil }

        await rooms.removeFromList(relayUrl: relay, groupId: "other-group")
        #expect(!socket.cancelled)
        pantry.answerLogins()

        #expect(worked(await joining.value))
        #expect(transport.opened.count == 1)
        await tearDown(rooms, pool)
    }

    /// An account added without its key can't sign the join.
    @Test func aJoinThatCannotBeSigned_closesItsConnection() async throws {
        let transport = FakeGroupTransport()
        let (_, pool, other) = try makeRooms(transport)
        let flag = "watch_only_\(other.pubkey)"
        UserDefaults.standard.set(true, forKey: flag)
        defer { UserDefaults.standard.removeObject(forKey: flag) }
        let rooms = GroupListViewModel(keypair: Keypair(privkey: "", pubkey: other.pubkey), pool: pool, sendList: { _, _ in })

        #expect(!worked(await rooms.joinGroup(relayUrl: relay, groupId: group)))

        #expect(try #require(transport.latest).cancelled)
        #expect(await pool.authState(relayUrl: relay) == nil)
    }

    /// Issue #350.
    @Test func aFailedJoin_leavesTheNextAccountsConnectionOpen() async throws {
        try await switchAccounts(during: { [relay] in await self.worked($0.joinGroup(relayUrl: relay, groupId: "other-group")) })
    }

    @Test func aFailedNewRoom_leavesTheNextAccountsConnectionOpen() async throws {
        try await switchAccounts(during: { [relay] in await self.worked($0.createGroup(relayUrl: relay, groupId: Nip29.generateGroupId(), name: "New room")) })
    }

    /// Both accounts are in the room, so their subscriptions have the same names.
    @Test func takingARoomOffTheList_leavesTheNextAccountsSubscriptionsOpen() async throws {
        try await switchAccounts(during: { [relay, group] in
            let left = await self.worked($0.leaveGroup(relayUrl: relay, groupId: group))
            await $0.removeFromList(relayUrl: relay, groupId: group)
            return left
        }, firstIsInTheRoom: true)
    }

    @Test func anAccountsOwnFailedJoin_closesItsConnection() async throws {
        let transport = FakeGroupTransport(answer: { [pantry = Pantry(acceptsLogin: false)] in pantry.answer($0, $1) })
        let (rooms, pool, _) = try makeRooms(transport)

        #expect(!worked(await rooms.joinGroup(relayUrl: relay, groupId: group)))

        #expect(try #require(transport.latest).cancelled)
        #expect(await pool.authState(relayUrl: relay) == nil)
    }

    @Test func aConnectionLostDuringTheLogin_endsTheWait() async throws {
        let pantry = Pantry(loginTime: 60)
        let transport = FakeGroupTransport(answer: { pantry.answer($0, $1) })
        let (_, pool, keypair) = try makeRooms(transport)
        await pool.ensureRelay(relay, keypair: keypair)
        let event = try await change(keypair)
        var result: GroupRelayPool.PublishResult?
        let sending = Task { result = await pool.publishWithAuthRetry(event, to: relay, loginWaitSeconds: 0.1) }
        let socket = try #require(transport.latest)
        // The request for the login is over, and the change waits for the login itself.
        await eventually { socket.sent.contains { $0.hasPrefix("[\"CLOSE\",\"grp-login-") } && socket.sentAuthEventId != nil }
        #expect(result == nil && socket.sentAuthEventId != nil)

        socket.dropConnection()

        await eventually { result != nil }
        #expect(result == .network)
        sending.cancel()
        await pool.shutdownAll()
    }

    private func change(_ keypair: Keypair) async throws -> NostrEvent {
        try await Signer.sign(keypair: keypair, kind: Nip29.kindJoinRequest, tags: [["h", group]], content: "")
    }

    @Test func aRelayWithoutALogin_getsTheChangeAtOnce() async throws {
        let transport = FakeGroupTransport(answer: { socket, text in
            FakeGroupSocket.withoutLogin(socket, text)
            let frame = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [Any]
            if let id = (frame?[1] as? [String: Any])?["id"] as? String { socket.feed("[\"OK\",\"\(id)\",true,\"\"]") }
        })
        let (_, pool, keypair) = try makeRooms(transport)
        await pool.ensureRelay(relay, keypair: keypair)
        let start = Date()

        let result = await pool.publishWithAuthRetry(try await change(keypair), to: relay, loginWaitSeconds: 15)

        #expect(result == .ok)
        #expect(Date().timeIntervalSince(start) < 8)
        // The request for the login is closed again.
        let sent = try #require(transport.latest).sent
        #expect(sent.contains { $0.hasPrefix("[\"CLOSE\",\"grp-login-") })
        await pool.shutdownAll()
    }

    @Test func aRelayThatDoesNotAnswerTheRequest_getsTheChangeAfterTheWait() async throws {
        let transport = FakeGroupTransport(answer: { _, _ in })
        let (_, pool, keypair) = try makeRooms(transport)
        await pool.ensureRelay(relay, keypair: keypair)

        let start = Date()

        let result = await pool.publishWithAuthRetry(try await change(keypair), to: relay, loginWaitSeconds: 0.2, publishTimeout: 0.2)

        #expect(result == .timeout)
        #expect(Date().timeIntervalSince(start) < 8)
        #expect(try #require(transport.latest).sent.filter { $0.hasPrefix("[\"EVENT\"") }.count == 1)
        await pool.shutdownAll()
    }

    @Test func whenTheConnectionFailsToOpen_nothingWaits() async throws {
        let transport = FakeGroupTransport(openAtOnce: 0, answer: { _, _ in })
        let (_, pool, keypair) = try makeRooms(transport)
        await pool.ensureRelay(relay, keypair: keypair)
        try #require(transport.latest).opening.settle(false)
        let start = Date()

        let result = await pool.publishWithAuthRetry(try await change(keypair), to: relay, loginWaitSeconds: 15)

        #expect(result == .network)
        #expect(Date().timeIntervalSince(start) < 8)
        await pool.shutdownAll()
    }
}

private extension GroupRelayPool {
    /// All in one step, so the end of the cancelled reader's request comes after it.
    func replace(_ reader: Task<Void, Never>, relayUrl: String, filter: NostrFilter, subId: String, ownedBy pubkey: String) -> AsyncStream<GroupSubEvent> {
        reader.cancel()
        cancelSubscription(relayUrl: relayUrl, subId: subId, ownedBy: pubkey)
        return subscribe(relayUrl: relayUrl, filter: filter, subId: subId, ownedBy: pubkey)
    }
}
