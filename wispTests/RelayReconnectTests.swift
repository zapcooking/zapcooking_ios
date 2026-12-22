import Foundation
import Network
import Testing
@testable import wisp

/// A relay that failed is left alone for a while, unless a person is waiting for it. The
/// real pool, against a relay on this machine that starts late.
@Suite(.serialized)
@MainActor
struct RelayReconnectTests {

    /// Counts the requests it gets, by id.
    private nonisolated final class LateRelay: @unchecked Sendable {
        private var listener: NWListener?
        private let queue = DispatchQueue(label: "late-relay")
        private let lock = NSLock()
        private var connections: [NWConnection] = []
        private var ids: [String] = []
        private var drops = false
        private let delay: TimeInterval

        /// `delay`: how long it takes to accept a connection.
        init(delay: TimeInterval = 0) { self.delay = delay }

        /// Closes every new connection at once, so no request arrives.
        var dropping: Bool {
            get { lock.withLock { drops } }
            set { lock.withLock { drops = newValue } }
        }

        var requests: [String] { lock.withLock { ids } }
        var connectionCount: Int { lock.withLock { connections.count } }

        /// Starts on `port`, or any free one, and returns it.
        func start(port: NWEndpoint.Port = .any) async throws -> NWEndpoint.Port {
            let parameters = NWParameters.tcp
            parameters.allowLocalEndpointReuse = true
            parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: port)
            parameters.defaultProtocolStack.applicationProtocols.insert(NWProtocolWebSocket.Options(), at: 0)
            let listener = try NWListener(using: parameters)
            self.listener = listener
            listener.newConnectionHandler = { [self] connection in
                if dropping { return connection.cancel() }
                lock.withLock { connections.append(connection) }
                queue.asyncAfter(deadline: .now() + delay) { [self] in
                    connection.start(queue: queue)
                    receive(on: connection)
                }
            }
            return try await withCheckedThrowingContinuation { done in
                listener.stateUpdateHandler = { state in
                    switch state {
                    case .ready:
                        listener.stateUpdateHandler = nil
                        done.resume(returning: listener.port!)
                    case .failed(let error):
                        listener.stateUpdateHandler = nil
                        done.resume(throwing: error)
                    default: break
                    }
                }
                listener.start(queue: queue)
            }
        }

        func stop() {
            listener?.cancel()
            lock.withLock { connections }.forEach { $0.cancel() }
        }

        private func receive(on connection: NWConnection) {
            connection.receiveMessage { [self] data, _, _, error in
                guard error == nil, let data else { return }
                if let frame = try? JSONSerialization.jsonObject(with: data) as? [Any], frame.first as? String == "REQ",
                   let id = frame.dropFirst().first as? String {
                    lock.withLock { ids.append(id) }
                }
                receive(on: connection)
            }
        }
    }

    private func eventually(_ done: () -> Bool) async -> Bool {
        for _ in 0..<150 {
            if done() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return false
    }

    private func ask(_ id: String, _ pool: RelayConnectionPool, _ url: String, reconnectNow: Bool = false) async throws {
        await pool.register(
            subId: id, relays: [(url: try #require(URL(string: url)), req: "[\"REQ\",\"\(id)\",{\"kinds\":[0]}]")],
            account: nil, sink: RelaySink(onEvent: { _, _ in }), reconnectNow: reconnectNow
        )
    }

    enum Outage: CaseIterable {
        /// The connection ends with an error.
        case drops
        /// Nothing listens. iOS reports no error then, and holds on to the connection.
        case refuses
    }

    /// Hands over a pool whose relay was gone for a second and a half, and is back since.
    private func after(
        _ outage: Outage, waits: RelayWaits, keepAsking: Bool = true,
        _ test: (LateRelay, RelayConnectionPool, String) async throws -> Void
    ) async throws {
        var relay = LateRelay()
        relay.dropping = true
        let port = try await relay.start()
        if outage == .refuses { relay.stop() }
        let url = "ws://127.0.0.1:\(port.rawValue)"
        let pool = RelayConnectionPool(logins: RelayLogins(activeAccount: { nil }), waits: waits)
        try await ask("feed", pool, url)
        try await Task.sleep(for: .seconds(1.5))
        if !keepAsking { await pool.deregister(subId: "feed") }

        if outage == .refuses {
            relay = LateRelay()
            _ = try await relay.start(port: port)
        }
        relay.dropping = false
        defer { relay.stop() }
        try await test(relay, pool, url)
        for id in ["feed", "other", "save"] { await pool.deregister(subId: id) }
    }

    /// Fails five times in well under a second, then waits a minute.
    private let minuteAfterFive = RelayWaits(first: 0.01, longest: 0.02, afterFiveFailures: 60, unopened: 60, opening: 0.5)
    /// Waits a minute after the first failure.
    private let minuteAfterOne = RelayWaits(first: 60, longest: 60, afterFiveFailures: 60, unopened: 60, opening: 0.5)

    @Test(arguments: Outage.allCases) func afterAnOutage_aPersonsRequestConnectsAtOnce(_ outage: Outage) async throws {
        try await after(outage, waits: minuteAfterFive) { relay, pool, url in
            try await ask("other", pool, url)
            try await Task.sleep(for: .seconds(1))
            #expect(relay.connectionCount == 0, "other requests still wait")
            try await ask("save", pool, url, reconnectNow: true)
            #expect(await eventually { Set(relay.requests) == ["feed", "other", "save"] })
            #expect(relay.connectionCount == 1)
        }
    }

    @Test func afterOneFailure_aPersonsRequestConnectsAtOnce() async throws {
        try await after(.drops, waits: minuteAfterOne) { relay, pool, url in
            #expect(relay.connectionCount == 0)
            try await ask("save", pool, url, reconnectNow: true)
            #expect(await eventually { Set(relay.requests) == ["feed", "save"] })
        }
    }

    /// After five failures two waits follow each other, here one second and then a minute. Both are skipped.
    @Test func betweenTheTwoWaits_aPersonsRequestConnectsAtOnce() async throws {
        let waits = RelayWaits(first: 0.07, longest: 60, afterFiveFailures: 60, unopened: 60, opening: 0.5)
        try await after(.drops, waits: waits) { relay, pool, url in
            #expect(relay.connectionCount == 0)
            try await ask("save", pool, url, reconnectNow: true)
            #expect(await eventually { Set(relay.requests) == ["feed", "save"] })
        }
    }

    /// The earlier request ended during the wait.
    @Test(arguments: Outage.allCases) func whenNothingElseIsAsking_aPersonsRequestConnectsAtOnce(_ outage: Outage) async throws {
        try await after(outage, waits: minuteAfterFive, keepAsking: false) { relay, pool, url in
            try await ask("save", pool, url, reconnectNow: true)
            #expect(await eventually { relay.requests == ["save"] })
        }
    }

    /// One tap is one try. A relay that's still down isn't tried over and over.
    @Test(arguments: Outage.allCases) func whenTheRelayIsStillDown_theWaitStartsAgain(_ outage: Outage) async throws {
        try await after(outage, waits: minuteAfterFive) { relay, pool, url in
            var again = relay
            relay.dropping = true
            if outage == .refuses { relay.stop() }
            try await ask("save", pool, url, reconnectNow: true)
            try await Task.sleep(for: .seconds(1))
            if outage == .refuses {
                again = LateRelay()
                _ = try await again.start(port: try #require(NWEndpoint.Port(String(url.split(separator: ":").last ?? ""))))
            }
            again.dropping = false
            defer { again.stop() }
            try await Task.sleep(for: .seconds(1))
            #expect(again.connectionCount == 0)
            try await ask("other", pool, url, reconnectNow: true)
            #expect(await eventually { !again.requests.isEmpty })
        }
    }

    /// Nobody is waiting, and iOS never reports that the relay refused.
    @Test func aConnectionThatNeverOpens_isStartedAgain() async throws {
        var waits = minuteAfterOne
        waits.unopened = 2
        try await after(.refuses, waits: waits) { relay, _, _ in
            #expect(relay.connectionCount == 0)
            #expect(await eventually { relay.requests == ["feed"] })
        }
    }

    /// It may just be slow, and starting it again would only make it slower.
    @Test func aConnectionThatWasJustStarted_isLeftAlone() async throws {
        var waits = minuteAfterOne
        waits.opening = 30
        try await after(.refuses, waits: waits) { relay, pool, url in
            try await ask("save", pool, url, reconnectNow: true)
            try await Task.sleep(for: .seconds(1))
            #expect(relay.connectionCount == 0)
        }
    }

    /// With the waits the app uses.
    @Test func aRelayThatTakesFiveSeconds_isConnectedOnce() async throws {
        let relay = LateRelay(delay: 5)
        let url = "ws://127.0.0.1:\(try await relay.start().rawValue)"
        defer { relay.stop() }
        let pool = RelayConnectionPool(logins: RelayLogins(activeAccount: { nil }))
        try await ask("feed", pool, url)
        for id in ["save", "again"] {
            try await Task.sleep(for: .seconds(2.2))
            try await ask(id, pool, url, reconnectNow: true)
        }
        #expect(await eventually { Set(relay.requests) == ["feed", "save", "again"] })
        #expect(relay.connectionCount == 1)
        for id in ["feed", "save", "again"] { await pool.deregister(subId: id) }
    }
}
