import Foundation
import Testing
@testable import wisp

/// Issue #328: a room you couldn't leave stays, and a reaction that wasn't sent is taken back.
/// Nothing here goes online.
@Suite @MainActor struct GroupLeaveAndReactionTests {
    private let relay = "wss://fake.relay.test"
    private let group = "test-group"

    private final class SentLists { var count = 0 }

    private struct Setup {
        let keypair: Keypair
        let transport: FakeGroupTransport
        let pool: GroupRelayPool
        let rooms: GroupListViewModel
        let lists: SentLists
    }

    private func setUp(openAtOnce: Int = .max, watchOnly: Bool = false) async throws -> Setup {
        let priv = Schnorr.randomPrivkey()
        let keypair = Keypair(privkey: watchOnly ? "" : Hex.encode(priv),
                              pubkey: Hex.encode(try Schnorr.xonlyPubkey(privkey32: priv)))
        let transport = FakeGroupTransport(openAtOnce: openAtOnce)
        let pool = GroupRelayPool(transport: transport)
        let lists = SentLists()
        let rooms = GroupListViewModel(keypair: keypair, pool: pool, sendList: { _, _ in lists.count += 1 })
        rooms.repository.addGroup(relayUrl: relay, groupId: group)
        await pool.ensureRelay(relay, keypair: keypair)
        return Setup(keypair: keypair, transport: transport, pool: pool, rooms: rooms, lists: lists)
    }

    private func tearDown(_ setup: Setup) async {
        setup.rooms.repository.removeGroup(relayUrl: relay, groupId: group)
        await setup.pool.shutdownAll()
    }

    private func eventually(_ condition: () async -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return await condition()
    }

    /// Waits for the event that was sent and answers it.
    private func answer(_ socket: FakeGroupSocket, accepted: Bool, _ message: String = "") async throws {
        var sent: [String] { socket.sent.filter { $0.hasPrefix("[\"EVENT\"") } }
        #expect(await eventually { sent.count == 1 })
        let data = Data(try #require(sent.first).utf8)
        let frame = try #require(try JSONSerialization.jsonObject(with: data) as? [Any])
        let id = try #require((frame[1] as? [String: Any])?["id"] as? String)
        socket.feed("[\"OK\",\"\(id)\",\(accepted),\"\(message)\"]")
    }

    /// Leaves the room while the relay answers as given.
    private func leave(_ setup: Setup, accepted: Bool, _ message: String = "") async throws -> Result<Void, AdminError> {
        let leaving = Task { await setup.rooms.leaveGroup(relayUrl: relay, groupId: group) }
        try await answer(try #require(setup.transport.latest), accepted: accepted, message)
        return await leaving.value
    }

    private func logIn(_ setup: Setup) async throws {
        let socket = try #require(setup.transport.latest)
        socket.feed("[\"AUTH\",\"challenge\"]")
        #expect(await eventually { socket.sentAuthEventId != nil })
        socket.feed("[\"OK\",\"\(try #require(socket.sentAuthEventId))\",true,\"\"]")
        #expect(await eventually { await setup.pool.authState(relayUrl: relay) == .authenticated })
    }

    private func error(_ result: Result<Void, AdminError>) -> AdminError? {
        if case .failure(let error) = result { return error }
        return nil
    }

    private func roomIsThere(_ setup: Setup) -> Bool {
        setup.rooms.repository.getRoom(relayUrl: relay, groupId: group) != nil
    }

    // MARK: - Leaving

    @Test func withoutAConnection_theRoomStays() async throws {
        let setup = try await setUp(openAtOnce: 1)
        let socket = try #require(setup.transport.latest)
        socket.dropConnection()
        #expect(await eventually { socket.cancelled })

        let result = await setup.rooms.leaveGroup(relayUrl: relay, groupId: group)

        #expect(error(result) == .network)
        #expect(roomIsThere(setup))
        #expect(setup.lists.count == 0)
        await tearDown(setup)
    }

    @Test func whenTheRelayAccepts_theRoomGoes() async throws {
        let setup = try await setUp()

        let result = try await leave(setup, accepted: true)

        #expect(error(result) == nil)
        #expect(!roomIsThere(setup))
        #expect(setup.lists.count == 1)
        await tearDown(setup)
    }

    /// Pantry's answer to a request that arrives before the login.
    @Test func refusedBeforeTheLogin_theRoomStays() async throws {
        let setup = try await setUp()
        let message = "restricted: kind 9022 requires authentication on this relay"

        let result = try await leave(setup, accepted: false, message)

        #expect(error(result) == .rejected(message: message))
        #expect(roomIsThere(setup))
        #expect(setup.lists.count == 0)
        await tearDown(setup)
    }

    /// The room was deleted, or an admin removed you. Otherwise it could never be taken off the phone.
    @Test func notAMemberAnymore_theRoomGoes() async throws {
        let setup = try await setUp()

        let result = try await leave(setup, accepted: false, "invalid: not a member of this group")

        #expect(error(result) == nil)
        #expect(!roomIsThere(setup))
        await tearDown(setup)
    }

    @Test func refusedAfterTheLogin_theRoomGoes() async throws {
        let setup = try await setUp()
        try await logIn(setup)

        let result = try await leave(setup, accepted: false, "restricted: this pubkey is banned from this relay")

        #expect(error(result) == nil)
        #expect(!roomIsThere(setup))
        await tearDown(setup)
    }

    @Test func aWatchOnlyAccount_canStillTakeTheRoomOffThePhone() async throws {
        let setup = try await setUp(watchOnly: true)

        let result = await setup.rooms.leaveGroup(relayUrl: relay, groupId: group)

        #expect(error(result) == nil)
        #expect(!roomIsThere(setup))
        await tearDown(setup)
    }

    // MARK: - Removing from the list

    private func roomInfo(_ setup: Setup) -> GroupRoomViewModel {
        GroupRoomViewModel(keypair: setup.keypair, relayUrl: relay, groupId: group,
                           repository: setup.rooms.repository, pool: setup.pool)
    }

    /// Room info after leaving failed, because the relay can't be reached.
    private func afterAFailedLeave(_ setup: Setup) async throws -> GroupRoomViewModel {
        let model = roomInfo(setup)
        try #require(setup.transport.latest).opening.settle(false)
        #expect(await model.leave(setup.rooms) == false)
        return model
    }

    @Test func removingIsOffered_onlyAfterAFailedLeave() async throws {
        let setup = try await setUp(openAtOnce: 0)
        let model = roomInfo(setup)
        #expect(!model.couldNotLeave)
        #expect(await model.removeFromList(setup.rooms) == false)
        #expect(roomIsThere(setup))

        let leaving = Task { await model.leave(setup.rooms) }
        #expect(await eventually { model.isLeaving })
        #expect(!model.couldNotLeave)
        try #require(setup.transport.latest).opening.settle(false)
        #expect(await leaving.value == false)

        #expect(model.couldNotLeave && !model.isLeaving)
        // Not pressed: the group stays.
        #expect(roomIsThere(setup))
        #expect(setup.lists.count == 0)
        await tearDown(setup)
    }

    @Test func removingIsNotOffered_whenLeavingWorks() async throws {
        let setup = try await setUp()
        let model = roomInfo(setup)
        let leaving = Task { await model.leave(setup.rooms) }
        try await answer(try #require(setup.transport.latest), accepted: true)

        #expect(await leaving.value)
        #expect(!model.couldNotLeave && !roomIsThere(setup))
        await tearDown(setup)
    }

    @Test func removing_takesTheGroupOffTheList_withoutAskingTheRelay() async throws {
        let setup = try await setUp(openAtOnce: 0)
        let model = try await afterAFailedLeave(setup)

        #expect(await model.removeFromList(setup.rooms))

        #expect(!roomIsThere(setup))
        #expect(setup.lists.count == 1)
        #expect(!model.couldNotLeave)
        #expect(!setup.transport.opened.flatMap(\.sent).contains { $0.hasPrefix("[\"EVENT\"") })
        await tearDown(setup)
    }

    @Test func comingBackToRoomInfo_offersOnlyLeaving() async throws {
        let setup = try await setUp(openAtOnce: 0)
        let model = try await afterAFailedLeave(setup)

        model.forgetFailedLeave()

        #expect(!model.couldNotLeave)
        #expect(await model.removeFromList(setup.rooms) == false)
        #expect(roomIsThere(setup))
        await tearDown(setup)
    }

    // MARK: - Reactions

    private func withMessage(_ setup: Setup) -> GroupRoomViewModel {
        setup.rooms.repository.addMessage(
            GroupMessage(id: "message", senderPubkey: "someone", content: "hi", createdAt: 1,
                         replyToId: nil, emojiTags: [:]),
            relayUrl: relay, groupId: group)
        return GroupRoomViewModel(keypair: setup.keypair, relayUrl: relay, groupId: group,
                                  repository: setup.rooms.repository, pool: setup.pool)
    }

    private func react(_ model: GroupRoomViewModel) async {
        await model.sendReaction(messageId: "message", targetPubkey: "someone", emoji: "+")
    }

    private func reactions(_ model: GroupRoomViewModel) -> [String: [String]]? {
        model.room?.messages.first?.reactions
    }

    @Test func aReactionThatWasNotSent_isTakenBack() async throws {
        let setup = try await setUp(openAtOnce: 0)
        let model = withMessage(setup)
        let reacting = Task { await react(model) }
        #expect(await eventually { reactions(model) == ["+": [setup.keypair.pubkey]] })

        try #require(setup.transport.latest).opening.settle(false)
        await reacting.value

        #expect(reactions(model) == [:])
        await tearDown(setup)
    }

    @Test func otherReactionsStay_whenOneIsTakenBack() async throws {
        let setup = try await setUp(openAtOnce: 0)
        let model = withMessage(setup)
        setup.rooms.repository.addReaction(messageId: "message", reactorPubkey: "friend", emoji: "+",
                                           emojiUrl: nil, relayUrl: relay, groupId: group)
        try #require(setup.transport.latest).opening.settle(false)

        await react(model)

        #expect(reactions(model) == ["+": ["friend"]])
        await tearDown(setup)
    }

    @Test func anEarlierReaction_isNotTakenBack() async throws {
        let setup = try await setUp(openAtOnce: 0)
        let model = withMessage(setup)
        setup.rooms.repository.addReaction(messageId: "message", reactorPubkey: setup.keypair.pubkey, emoji: "+",
                                           emojiUrl: nil, relayUrl: relay, groupId: group)
        try #require(setup.transport.latest).opening.settle(false)

        await react(model)

        #expect(reactions(model) == ["+": [setup.keypair.pubkey]])
        await tearDown(setup)
    }

    @Test func aReactionTheRelayAccepts_stays() async throws {
        let setup = try await setUp()
        let model = withMessage(setup)
        let reacting = Task { await react(model) }
        try await answer(try #require(setup.transport.latest), accepted: true)
        await reacting.value

        #expect(reactions(model) == ["+": [setup.keypair.pubkey]])
        await tearDown(setup)
    }
}
