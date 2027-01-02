import Foundation
import Network
import Testing
@testable import wisp

/// The real relay pool and reader against a relay on this machine. Checks what the
/// fakes assume: that a relay counts as connected only once it really is.
@Suite(.serialized)
@MainActor
struct PlannerSocketTests {

    /// A relay that sends `events` and finishes, or (`upgrades: false`) takes the
    /// connection and never answers the WebSocket handshake.
    private nonisolated final class LocalRelay: @unchecked Sendable {
        private let listener: NWListener
        private let queue = DispatchQueue(label: "local-relay")
        private var connections: [NWConnection] = []
        private let events: [String]
        var finishes: Int

        /// `finishes`: how many times it sends `EOSE`.
        init(events: [String], upgrades: Bool, finishes: Int = 1) throws {
            self.events = events
            self.finishes = finishes
            let parameters = NWParameters.tcp
            parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
            if upgrades {
                parameters.defaultProtocolStack.applicationProtocols.insert(NWProtocolWebSocket.Options(), at: 0)
            }
            listener = try NWListener(using: parameters)
            listener.newConnectionHandler = { [self] connection in
                connections.append(connection)
                connection.start(queue: queue)
                if upgrades { receive(on: connection) }
            }
        }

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
            queue.async { [self] in
                listener.cancel()
                connections.forEach { $0.cancel() }
            }
        }

        private func receive(on connection: NWConnection) {
            connection.receiveMessage { [self] data, _, _, error in
                guard error == nil, let data else { return }
                if let frame = try? JSONSerialization.jsonObject(with: data) as? [Any],
                   frame.first as? String == "REQ", let subId = frame[1] as? String {
                    for event in events { send("[\"EVENT\",\"\(subId)\",\(event)]", on: connection) }
                    for _ in 0..<finishes { send("[\"EOSE\",\"\(subId)\"]", on: connection) }
                }
                receive(on: connection)
            }
        }

        private func send(_ text: String, on connection: NWConnection) {
            let context = NWConnection.ContentContext(
                identifier: "text", metadata: [NWProtocolWebSocket.Metadata(opcode: .text)]
            )
            connection.send(content: Data(text.utf8), contentContext: context, completion: .idempotent)
        }
    }

    private let week = PlannerWorld.week

    @Test func readsARecordFromARealRelay() async throws {
        let world = PlannerWorld(), me = try world.account()
        let event = try await world.record(me, at: 100, .text(.mon, .dinner, "Soup"))
        let relay = try LocalRelay(events: [event.toJSON()], upgrades: true)
        defer { relay.stop() }
        let url = await relay.start()
        let read = await PlannerRelayReader().read(
            weeks: [week], author: me.pubkey, relays: PlannerRelays(own: [url], extra: []), everyRelay: true
        )[week]
        #expect(read?.events.map(\.id) == [event.id])
        #expect(read?.complete == true)
        #expect(read?.unfinished.isEmpty == true)
    }

    /// Each relay is a number of `EOSE`s. Connected ones that send none are silent.
    private func lookUp(_ finishes: [Int]) async throws -> RelayListRepository.WriteRelayLookup {
        let relays = try finishes.map { try LocalRelay(events: [], upgrades: true, finishes: $0) }
        defer { relays.forEach { $0.stop() } }
        var urls: [String] = []
        for relay in relays { urls.append(await relay.start()) }
        let repository = RelayListRepository(lookup: OwnEventReader(counted: urls, extra: { _ in [] }, limit: 2))
        return await repository.lookUpWriteRelays(try PlannerWorld().account().pubkey)
    }

    @Test("No relay list needs more than half of the indexers, each counted once", arguments: [
        ([1, 0, 0, 0, 0], false),
        ([1, 1, 1, 0, 0], true),
        ([2, 1, 0, 0, 0], false),
        ([5, 0, 0, 0, 0], false),
    ])
    func noRelayList(finishes: [Int], isProof: Bool) async throws {
        #expect(try await lookUp(finishes) == (isProof ? .noList : .failed))
    }

    @Test func aFailedRelayListLookupIsNotRemembered() async throws {
        let relay = try LocalRelay(events: [], upgrades: true), silent = try LocalRelay(events: [], upgrades: true, finishes: 0)
        defer { relay.stop(); silent.stop() }
        let urls = [await relay.start(), await silent.start()]
        let pubkey = try PlannerWorld().account().pubkey
        let repository = RelayListRepository(lookup: OwnEventReader(counted: urls, extra: { _ in [] }, limit: 1))
        #expect(await repository.lookUpWriteRelays(pubkey) == .failed)
        #expect(await repository.lookUpWriteRelays(pubkey) == .failed, "a remembered one would say there's no list")
        silent.finishes = 1
        #expect(await repository.lookUpWriteRelays(pubkey) == .noList)
    }

    @Test func otherCallersStillCountEveryEose() async throws {
        let relay = try LocalRelay(events: [], upgrades: true, finishes: 2)
        let silent = try LocalRelay(events: [], upgrades: true, finishes: 0)
        defer { relay.stop(); silent.stop() }
        let urls = [await relay.start(), await silent.start()]
        func count(once: Bool) async -> Int {
            await RelayPool.queryDetailed(
                relays: urls, filter: NostrFilter(kinds: [10002]), timeout: 1, waitForAllRelays: true, eachRelayOnce: once
            ).relaysResponded
        }
        #expect(await count(once: false) == 2)
        #expect(await count(once: true) == 1)
    }

    /// Half of the relays that keep lists must finish, so one of three isn't enough
    /// even when it finishes twice.
    @Test("Saved recipe lists: each relay counts once", arguments: [([2, 0, 0], false), ([1, 1, 0], true)])
    func savedListsCountEachRelayOnce(finishes: [Int], confirmed: Bool) async throws {
        let relays = try finishes.map { try LocalRelay(events: [], upgrades: true, finishes: $0) }
        defer { relays.forEach { $0.stop() } }
        var urls: [String] = []
        for relay in relays { urls.append(await relay.start()) }
        let fetch = await RecipeBookmarkRepository.Environment.production.fetchLists(urls, try PlannerWorld().account().pubkey)
        #expect(fetch.confirmed == confirmed)
    }

    @Test func aRelayThatNeverFinishesConnectingIsNotConnected() async throws {
        let relay = try LocalRelay(events: [], upgrades: false)
        defer { relay.stop() }
        let url = await relay.start()
        let transport = PlannerRelayTransport.live
        let sink = RelaySink(onEvent: { _, _ in })
        await transport.subscribe("mp-test", [url], NostrFilter(kinds: [30078]), sink)
        try await Task.sleep(for: .seconds(1))
        #expect(await transport.connected("mp-test").isEmpty)
        await transport.unsubscribe("mp-test")
    }
}
