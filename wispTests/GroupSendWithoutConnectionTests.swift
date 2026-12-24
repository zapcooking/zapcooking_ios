import Foundation
import Testing
@testable import wisp

/// Issue #328, step 1: a chat room message that never left the phone must not look sent.
/// Nothing here goes online.
@Suite @MainActor struct GroupSendWithoutConnectionTests {
    private let relay = "wss://fake.relay.test"
    private let group = "test-group"

    private func makeKeypair() throws -> Keypair {
        let priv = Schnorr.randomPrivkey()
        return Keypair(privkey: Hex.encode(priv), pubkey: Hex.encode(try Schnorr.xonlyPubkey(privkey32: priv)))
    }

    private func note(_ keypair: Keypair) async throws -> NostrEvent {
        try await Signer.sign(keypair: keypair, kind: 9, tags: [["h", group]], content: "hi")
    }

    private func eventually(_ condition: () async -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return await condition()
    }

    private func events(_ transport: FakeGroupTransport) -> [String] {
        transport.opened.flatMap(\.sent).filter { $0.hasPrefix("[\"EVENT\"") }
    }

    /// Runs `body` with a room on a relay whose sockets open as `transport` says.
    private func withRoom(_ transport: FakeGroupTransport,
                          _ body: (GroupRoomViewModel, FakeGroupSocket) async throws -> Void) async throws {
        let keypair = try makeKeypair()
        let pool = GroupRelayPool(transport: transport)
        let repository = GroupRepository(ownerPubkey: keypair.pubkey)
        repository.addGroup(relayUrl: relay, groupId: group)
        await pool.ensureRelay(relay, keypair: keypair)
        let model = GroupRoomViewModel(keypair: keypair, relayUrl: relay, groupId: group,
                                       repository: repository, pool: pool)
        model.messageText = "Dinner at seven"
        try await body(model, try #require(transport.latest))
        repository.removeGroup(relayUrl: relay, groupId: group)
        await pool.shutdownAll()
    }

    private func expectNotSent(_ model: GroupRoomViewModel, _ transport: FakeGroupTransport) {
        #expect(model.messageText == "Dinner at seven")
        #expect(model.sendError == "Network error")
        #expect(model.room?.messages.isEmpty == true)
        #expect(!model.isSending)
        #expect(events(transport).isEmpty)
    }

    @Test func afterADrop_theMessageStaysInTheBox() async throws {
        // The next connection never opens, so a slow test can't be saved by it.
        let transport = FakeGroupTransport(openAtOnce: 1)
        try await withRoom(transport) { model, socket in
            socket.dropConnection()
            #expect(await eventually { socket.cancelled })

            await model.sendMessage()

            expectNotSent(model, transport)
        }
    }

    @Test func whenTheConnectionFailsToOpen_theMessageStaysInTheBox() async throws {
        let transport = FakeGroupTransport(openAtOnce: 0)
        try await withRoom(transport) { model, socket in
            let sending = Task { await model.sendMessage() }
            #expect(await eventually { model.isSending })
            try await Task.sleep(for: .milliseconds(100))
            #expect(events(transport).isEmpty)

            socket.opening.settle(false)
            socket.dropConnection()
            await sending.value

            expectNotSent(model, transport)
        }
    }

    @Test func aMessageGivenUpOn_isNotSentOnceTheConnectionOpens() async throws {
        let transport = FakeGroupTransport(openAtOnce: 0)
        let pool = GroupRelayPool(transport: transport)
        let keypair = try makeKeypair()
        await pool.ensureRelay(relay, keypair: keypair)

        #expect(await pool.publish(try await note(keypair), to: relay, timeout: 0.1) == .network)

        try #require(transport.latest).opening.settle(true)
        try await Task.sleep(for: .milliseconds(200))
        #expect(events(transport).isEmpty)
    }

    @Test func aConnectionThatOpensInTime_sendsTheMessage() async throws {
        let transport = FakeGroupTransport(openAtOnce: 0)
        try await withRoom(transport) { model, socket in
            let sending = Task { await model.sendMessage() }
            #expect(await eventually { model.isSending })
            socket.opening.settle(true)
            #expect(await eventually { events(transport).count == 1 })

            let data = Data(try #require(events(transport).first).utf8)
            let frame = try #require(try JSONSerialization.jsonObject(with: data) as? [Any])
            let id = try #require((frame[1] as? [String: Any])?["id"] as? String)
            socket.feed("[\"OK\",\"\(id)\",true,\"\"]")
            await sending.value

            #expect(model.messageText.isEmpty && model.sendError == nil)
            #expect(model.room?.messages.map(\.id) == [id])
        }
    }

    /// The relay may have it, so this isn't "not sent". Unchanged by step 1.
    @Test func aMessageSentWithoutAnAnswer_stillTimesOut() async throws {
        let transport = FakeGroupTransport()
        let pool = GroupRelayPool(transport: transport)
        let keypair = try makeKeypair()
        await pool.ensureRelay(relay, keypair: keypair)

        // Long enough for the message to leave on a busy machine.
        #expect(await pool.publish(try await note(keypair), to: relay, timeout: 2) == .timeout)
        #expect(events(transport).count == 1)
    }

    @Test func aRealSocketThatCannotConnect_saysSo() async throws {
        // Nothing listens on port 1 of this machine.
        let socket = URLSessionGroupRelaySocket(url: try #require(URL(string: "ws://127.0.0.1:1")))
        socket.resume()
        #expect(await socket.opened() == false)
        socket.cancel()
    }
}
