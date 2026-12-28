import Foundation
import Testing
@testable import wisp

/// A change to a room is done only when the relay says so. A refusal or no answer is shown,
/// and the phone keeps what it had. Nothing here goes online.
@Suite @MainActor struct GroupChangeAnswerTests {
    private let relay = "wss://fake.relay.test"
    private let group = "test-group"
    private let member = String(repeating: "ab", count: 32)

    private let noAnswer = "The relay didn't answer in time, so we don't know if it worked. Try again."

    private final class SentLists { var count = 0 }

    private struct Setup {
        let transport: FakeGroupTransport
        let pool: GroupRelayPool
        let rooms: GroupListViewModel
        let lists: SentLists
        let info: GroupRoomViewModel
        let leaving: GroupLeaving
        /// The connection in use. A failed join closes it, and trying again opens another.
        @MainActor var socket: FakeGroupSocket { transport.opened[transport.opened.count - 1] }
    }

    private enum Answer { case accepted, refused(String), none }

    /// `wait` is how long the relay gets to answer.
    private func setUp(wait: TimeInterval = 10, withRoom: Bool = true) async throws -> Setup {
        let priv = Schnorr.randomPrivkey()
        let keypair = Keypair(privkey: Hex.encode(priv), pubkey: Hex.encode(try Schnorr.xonlyPubkey(privkey32: priv)))
        let transport = FakeGroupTransport(openAtOnce: .max)
        let pool = GroupRelayPool(transport: transport)
        let lists = SentLists()
        let rooms = GroupListViewModel(keypair: keypair, pool: pool, answerTimeout: wait,
                                       sendList: { _, _ in lists.count += 1 })
        // Open from the start.
        await pool.ensureRelay(relay, keypair: keypair)
        if withRoom { await rooms.silentJoin(relayUrl: relay, groupId: group, name: "Test room") }
        let info = GroupRoomViewModel(keypair: keypair, relayUrl: relay, groupId: group,
                                      repository: rooms.repository, pool: pool)
        try #require(transport.latest != nil)
        return Setup(transport: transport, pool: pool, rooms: rooms, lists: lists, info: info, leaving: GroupLeaving())
    }

    private func tearDown(_ setup: Setup) async {
        for room in setup.rooms.repository.joinedGroups {
            setup.rooms.repository.removeGroup(relayUrl: room.relayUrl, groupId: room.groupId)
        }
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

    /// Everything the app sent, on any connection.
    private func events(_ setup: Setup) -> [[String: Any]] {
        setup.transport.opened.flatMap(\.sent).compactMap { text in
            let frame = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [Any]
            return frame?.first as? String == "EVENT" ? frame?[1] as? [String: Any] : nil
        }
    }

    /// Does `change` while the relay answers the events it gets, in this order.
    private func relayAnswers<T>(_ setup: Setup, _ answers: Answer..., during change: @escaping @MainActor () async -> T) async throws -> T {
        let running = Task { await change() }
        for (n, answer) in answers.enumerated() {
            _ = await eventually { events(setup).count > n }
            let event = try #require(events(setup).dropFirst(n).first)
            let id = try #require(event["id"] as? String)
            switch answer {
            case .accepted: setup.socket.feed("[\"OK\",\"\(id)\",true,\"\"]")
            case .refused(let why): setup.socket.feed("[\"OK\",\"\(id)\",false,\"\(why)\"]")
            case .none: break
            }
        }
        return await running.value
    }

    private func error<T, E: Error>(_ result: Result<T, E>) -> E? {
        if case .failure(let error) = result { return error }
        return nil
    }

    private func roomIsThere(_ setup: Setup) -> Bool {
        setup.rooms.repository.getRoom(relayUrl: relay, groupId: group) != nil
    }

    /// How often the phone asked for the room's details, admins and members.
    private func timesAsked(_ setup: Setup) -> [Int] {
        ["meta", "admins", "members"].map { suffix in
            setup.socket.sent.filter { $0.hasPrefix("[\"REQ\",\"grp-\(suffix)-") }.count
        }
    }

    // MARK: - Deleting

    @Test func aDelete_takesTheRoomOff_onlyWhenTheRelayAccepts() async throws {
        let refusal = "restricted: only relay admin can delete groups"
        for (answer, expected) in [(Answer.accepted, nil), (.refused(refusal), .rejected(message: refusal)), (.none, .timeout)] as [(Answer, AdminError?)] {
            let setup = try await setUp(wait: expected == .timeout ? 0.3 : 10)

            let result = try await relayAnswers(setup, answer) { await setup.rooms.deleteGroup(relayUrl: relay, groupId: group) }

            #expect(error(result) == expected)
            #expect(roomIsThere(setup) == (expected != nil))
            #expect(setup.lists.count == (expected == nil ? 1 : 0))
            await tearDown(setup)
        }
    }

    // MARK: - Leaving

    @Test func leavingWithoutAnAnswer_keepsTheRoom_andOffersToRemoveIt() async throws {
        let setup = try await setUp(wait: 0.3)

        let left = try await relayAnswers(setup, .none) { await setup.leaving.leave(setup.rooms, relayUrl: relay, groupId: group) }

        #expect(!left && roomIsThere(setup))
        #expect(setup.leaving.whyNot == "You may still be a member. \(noAnswer)")
        #expect(setup.lists.count == 0)
        #expect(await setup.leaving.removeFromList(setup.rooms, relayUrl: relay, groupId: group))
        #expect(!roomIsThere(setup))
        await tearDown(setup)
    }

    @Test func aRefusedLeave_isShown() async throws {
        let setup = try await setUp()

        let left = try await relayAnswers(setup, .refused("error: try later")) { await setup.leaving.leave(setup.rooms, relayUrl: relay, groupId: group) }

        #expect(!left && roomIsThere(setup))
        #expect(setup.leaving.whyNot == "Couldn't leave the group. You may still be a member. The relay rejected the request: error: try later")
        await tearDown(setup)
    }

    // MARK: - Admin changes

    @Test func anInviteCode_isGivenOut_onlyWhenTheRelayHasIt() async throws {
        for (answer, expected) in [(Answer.accepted, nil), (.refused("no"), .rejected(message: "no")), (.none, .timeout)] as [(Answer, AdminError?)] {
            let setup = try await setUp(wait: expected == .timeout ? 0.3 : 10)
            let result = try await relayAnswers(setup, answer) { await setup.rooms.createInvite(relayUrl: relay, groupId: group) }
            #expect(error(result) == expected)
            await tearDown(setup)
        }
    }

    @Test func aRemovalWithoutAnAnswer_isShown_andTheRelayIsAskedAgain() async throws {
        let setup = try await setUp(wait: 0.3)
        #expect(await eventually { timesAsked(setup) == [1, 1, 1] })

        let problem = try await relayAnswers(setup, .none) { await setup.info.removeFromRoom(member, setup.rooms) }

        #expect(problem == RoomNotice(title: "We couldn't confirm the removal", message: noAnswer))
        #expect(timesAsked(setup) == [2, 2, 2])
        await tearDown(setup)
    }

    @Test func anAcceptedRemoval_showsTheRelaysNewMembers() async throws {
        let setup = try await setUp()
        #expect(await eventually { timesAsked(setup) == [1, 1, 1] })

        let problem = try await relayAnswers(setup, .accepted) { await setup.info.removeFromRoom(member, setup.rooms) }

        #expect(problem == nil)
        #expect(timesAsked(setup) == [2, 2, 2])
        await tearDown(setup)
    }

    @Test func aPromotion_isReported_unlessTheRelayAccepts() async throws {
        let refusal = "restricted: group admin access required"
        let refused = RoomNotice(title: "Couldn't promote that member", message: "The relay rejected the request: \(refusal)")
        let unknown = RoomNotice(title: "We couldn't confirm the promotion", message: noAnswer)
        for (answer, expected) in [(Answer.accepted, nil), (.refused(refusal), refused), (.none, unknown)] as [(Answer, RoomNotice?)] {
            let setup = try await setUp(wait: expected == unknown ? 0.3 : 10)
            let notice = try await relayAnswers(setup, answer) { await setup.info.promote(member, setup.rooms) }
            #expect(notice == expected)
            await tearDown(setup)
        }
    }

    // MARK: - Joining

    @Test func joiningWithoutAnAnswer_addsNothing_andTryingAgainWorks() async throws {
        let setup = try await setUp(wait: 2, withRoom: false)

        let first = try await relayAnswers(setup, .none) { await setup.rooms.joinGroup(relayUrl: relay, groupId: group) }
        #expect(error(first) == .timeout)
        #expect(!roomIsThere(setup))
        #expect(setup.lists.count == 0)

        // The relay had taken the first one after all.
        let second = try await relayAnswers(setup, .none, .refused("duplicate: already a member of this group")) {
            await setup.rooms.joinGroup(relayUrl: relay, groupId: group)
        }
        #expect(error(second) == nil)
        #expect(roomIsThere(setup))
        await tearDown(setup)
    }

    // MARK: - Creating

    private func create(_ setup: Setup, groupId: String = "new-room") async -> Result<CreatedGroup, AdminError> {
        await setup.rooms.createGroup(relayUrl: relay, groupId: groupId, name: "New room", isPrivate: true)
    }

    @Test func aNewRoom_isKeptOnlyWhenTheRelayAnswers() async throws {
        let setup = try await setUp(wait: 0.3, withRoom: false)

        let result = try await relayAnswers(setup, .none, .none) { await create(setup) }

        #expect(error(result) == .timeout)
        #expect(setup.rooms.repository.joinedGroups.isEmpty)
        #expect(setup.lists.count == 0)
        // Asked twice about the same room, so a relay can't end up with two.
        #expect(Set(events(setup).compactMap { $0["id"] as? String }).count == 1)
        await tearDown(setup)
    }

    @Test func aNewRoom_whoseFirstAnswerIsLost_isKept() async throws {
        let setup = try await setUp(wait: 2, withRoom: false)

        let result = try await relayAnswers(setup, .none, .refused("duplicate: group already exists"), .accepted) { await create(setup) }

        #expect(try result.get().settingsError == nil)
        #expect(setup.rooms.repository.joinedGroups.count == 1)
        await tearDown(setup)
    }

    @Test func tryingAgainAfterNoAnswer_asksForTheSameRoom() async throws {
        let setup = try await setUp(wait: 2, withRoom: false)
        var ids = NewRoomIds()
        let firstId = ids.id(on: relay)
        let first = try await relayAnswers(setup, .none, .none) { await create(setup, groupId: firstId) }
        #expect(error(first) == .timeout)

        // The relay had made the room after all. The tries differ only in the slash a person may add.
        let secondId = ids.id(on: relay + "/")
        let second = Task { await create(setup, groupId: secondId) }
        // The first try sent its event twice.
        #expect(await eventually { events(setup).count > 2 })
        let again = try #require(events(setup).dropFirst(2).first)
        let id = try #require(again["id"] as? String)
        setup.socket.feed("[\"OK\",\"\(id)\",false,\"duplicate: group already exists\"]")

        #expect(try await second.value.get().room.groupId == firstId)
        #expect(again["tags"] as? [[String]] == [["h", firstId]])
        #expect(setup.rooms.repository.joinedGroups.map(\.groupId) == [firstId])
        await tearDown(setup)
    }

    @Test func aNewRoom_asksWhoIsInIt_onceItsSettingsAreSaved() async throws {
        let setup = try await setUp(withRoom: false)

        let result = try await relayAnswers(setup, .accepted, .accepted) { await create(setup) }

        #expect(try result.get().settingsError == nil)
        #expect(timesAsked(setup) == [2, 2, 2])
        await tearDown(setup)
    }

    @Test func aRefusalAfterNoAnswer_isNotCertain() async throws {
        let setup = try await setUp(wait: 2, withRoom: false)
        let refusal = "restricted: kind 9007 requires authentication on this relay"

        let first = try await relayAnswers(setup, .none, .refused(refusal)) { await create(setup) }
        #expect(error(first) == .timeout)

        // Trying again from the sheet, for the same room.
        let second = Task { await create(setup) }
        #expect(await eventually { events(setup).count > 2 })
        let id = try #require(events(setup).dropFirst(2).first?["id"] as? String)
        setup.socket.feed("[\"OK\",\"\(id)\",false,\"\(refusal)\"]")
        #expect(error(await second.value) == .timeout)
        await tearDown(setup)
    }

    @Test func aRefusedNewRoom_isReportedAsRefused() async throws {
        let setup = try await setUp(withRoom: false)
        let result = try await relayAnswers(setup, .refused("no")) { await create(setup) }
        #expect(error(result) == .rejected(message: "no"))
        await tearDown(setup)
    }

    @Test func anotherRelay_getsItsOwnRoomId() {
        var ids = NewRoomIds()
        let first = ids.id(on: relay)
        #expect(ids.id(on: "wss://other.relay.test") != first)
        #expect(ids.id(on: relay) == first)
    }

    @Test func aNewRoom_whoseSettingsAreRefused_saysSo() async throws {
        let setup = try await setUp(withRoom: false)

        let result = try await relayAnswers(setup, .accepted, .refused("error: not saved")) { await create(setup) }

        #expect(try result.get().settingsError == .rejected(message: "error: not saved"))
        #expect(setup.rooms.repository.joinedGroups.count == 1)
        await tearDown(setup)
    }

    // MARK: - Texts

    @Test func withoutAnAnswer_noTextSaysItFailed() {
        typealias Room = GroupRoomViewModel
        for action in ["Create", "Delete", "Invite"] {
            #expect(Room.describe(.timeout, action: action) == noAnswer)
            #expect(Room.describe(.network, action: action) == "\(action) failed. Couldn't reach the relay.")
        }
        #expect(Room.describeJoin(.timeout) == noAnswer)
        #expect(Room.describeJoin(.network) == "Join failed. Couldn't reach the relay.")
        #expect(Room.describeSettings(.timeout) == "The room was created, but we don't know if its name and privacy were saved. Try again.")
        #expect(Room.describeSettings(.network) == "The room was created, but its name and privacy weren't saved. Couldn't reach the relay.")
        #expect(Room.joinNotice(.timeout) == RoomNotice(title: "We couldn't confirm that you joined", message: noAnswer))
        #expect(Room.joinNotice(.network) == RoomNotice(title: "Couldn't join the room", message: "Couldn't reach the relay."))
        #expect(Room.removalNotice(.network) == RoomNotice(title: "Couldn't remove that member", message: "Couldn't reach the relay."))
    }

    @Test func theLoginText_isTheSameEverywhere() {
        let text = "The relay wants you signed in. Try again."
        #expect(GroupRoomViewModel.describe(AdminError.notAuthenticated) == text)
        #expect(GroupRoomViewModel.describe(JoinError.authRequired) == text)
    }
}
