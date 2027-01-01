import Foundation
import Network
import Testing
@testable import wisp

/// The app's real relay connections, against a relay on this machine.
@Suite(.serialized)
@MainActor
struct PoolBiteRelaysTests {

    /// Sends the same frames for every request, with `SUB` as the request's name.
    private nonisolated final class MadeUpRelay: @unchecked Sendable {
        private let listener: NWListener
        private let queue = DispatchQueue(label: "bites-relay")
        private let lock = NSLock()
        private let frames: [String]
        private var received: [String] = []
        private var connections: [NWConnection] = []

        init(_ frames: [String]) throws {
            self.frames = frames
            let parameters = NWParameters.tcp
            parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
            parameters.defaultProtocolStack.applicationProtocols.insert(NWProtocolWebSocket.Options(), at: 0)
            listener = try NWListener(using: parameters)
        }

        var messages: [String] { lock.withLock { received } }

        func start() async throws -> String {
            listener.newConnectionHandler = { [self] connection in
                lock.withLock { connections.append(connection) }
                connection.start(queue: queue)
                receive(on: connection)
            }
            return try await withCheckedThrowingContinuation { done in
                listener.stateUpdateHandler = { [self] state in
                    switch state {
                    case .ready:
                        listener.stateUpdateHandler = nil
                        done.resume(returning: "ws://127.0.0.1:\(listener.port!.rawValue)")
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
            listener.cancel()
            lock.withLock { connections }.forEach { $0.cancel() }
        }

        private func receive(on connection: NWConnection) {
            connection.receiveMessage { [self] data, _, _, error in
                guard error == nil, let data else { return }
                lock.withLock { received.append(String(decoding: data, as: UTF8.self)) }
                if let frame = try? JSONSerialization.jsonObject(with: data) as? [Any], frame.first as? String == "REQ",
                   let id = frame.dropFirst().first as? String {
                    for text in frames {
                        let context = NWConnection.ContentContext(
                            identifier: "text", metadata: [NWProtocolWebSocket.Metadata(opcode: .text)]
                        )
                        connection.send(
                            content: Data(text.replacingOccurrences(of: "SUB", with: id).utf8), contentContext: context,
                            completion: .contentProcessed { _ in }
                        )
                    }
                }
                receive(on: connection)
            }
        }
    }

    private let cook = Data(repeating: 7, count: 32)
    private var pubkey: String { Hex.encode(try! Schnorr.xonlyPubkey(privkey32: cook)) }

    private func signed(_ content: String, at date: Int) throws -> NostrEvent {
        try NostrEvent.sign(
            privkey32: cook, pubkey: pubkey, kind: 34236, createdAt: date,
            tags: [["d", content], ["t", "foodstr"]], content: content
        )
    }

    private func frame(_ event: NostrEvent) -> String { "[\"EVENT\",\"SUB\",\(event.toJSON())]" }

    private func ask(_ frames: [String], timeout: TimeInterval = 5) async throws -> (answer: BiteAnswer, sent: [String]) {
        let relay = try MadeUpRelay(frames)
        let url = try await relay.start()
        defer { relay.stop() }
        let logins = RelayLogins(activeAccount: { nil })
        let pool = RelayConnectionPool(logins: logins)
        let filter = NostrFilter(kinds: BiteRules.clipKinds, tTags: ["foodstr"], limit: 100)
        let answer = await PoolBiteRelays(pool: pool, logins: logins).ask(url, [filter, NostrFilter(kinds: [5])], timeout)
        for _ in 0..<100 where relay.messages.count < 2 { try await Task.sleep(for: .milliseconds(20)) }
        return (answer, relay.messages)
    }

    @Test func aRelaysClipsArrive_inOneRequestThatIsClosedAfter() async throws {
        let clips = [try signed("one", at: 200), try signed("two", at: 100)]
        // Everything twice, as after a reconnect.
        let (answer, sent) = try await ask((clips + clips).map(frame) + ["[\"EOSE\",\"SUB\"]"])
        #expect(Set(answer.events.map(\.id)) == Set(clips.map(\.id)))
        #expect(answer.events.count == 2)
        #expect(answer.finished && answer.count == 2 && answer.oldest == 100)
        #expect(sent.count == 2)
        #expect(sent.first?.hasPrefix("[\"REQ\",\"bites-") == true)
        #expect(sent.last?.hasPrefix("[\"CLOSE\",\"bites-") == true)
    }

    @Test func forgedClipsAreLeftOut_butCountForThePage() async throws {
        let real = try signed("real", at: 200)
        let changed = NostrEvent(
            id: real.id, pubkey: real.pubkey, kind: real.kind, createdAt: 50, tags: real.tags, content: "changed", sig: real.sig
        )
        let unsigned = NostrEvent(
            id: String(repeating: "ab", count: 32), pubkey: pubkey, kind: 34236, createdAt: 10, tags: [], content: "",
            sig: String(repeating: "0", count: 128)
        )
        let (answer, _) = try await ask([frame(real), frame(unsigned), "[\"EOSE\",\"SUB\"]"])
        #expect(answer.events.map(\.id) == [real.id])
        #expect(answer.count == 2 && answer.oldest == 10)
        #expect(try await ask([frame(changed), "[\"EOSE\",\"SUB\"]"]).answer.events.isEmpty)
    }

    /// The app drops these before they get here. The relay counted them all the same.
    @Test func clipsByAnAccountTheAppBlocksCountForThePageToo() async throws {
        let real = try signed("real", at: 200)
        let blocked = NostrEvent(
            id: String(repeating: "cd", count: 32), pubkey: try #require(MuteRepository.appBlockedPubkeys.first), kind: 34236,
            createdAt: 20, tags: [], content: "", sig: ""
        )
        let (answer, _) = try await ask([frame(real), frame(blocked), "[\"EOSE\",\"SUB\"]"])
        #expect(answer.events.map(\.id) == [real.id])
        #expect(answer.count == 2 && answer.oldest == 20)
    }

    /// Signed properly, but written so that the hidden list and mutes wouldn't know the creator.
    @Test func aCreatorsKeyInUpperCaseIsRefused() throws {
        let odd = try NostrEvent.sign(
            privkey32: cook, pubkey: pubkey.uppercased(), kind: 34236, createdAt: 1, tags: [], content: ""
        )
        #expect(odd.hasValidSignature())
        #expect(!PoolBiteRelays.Inbox.isGenuine(odd))
        let real = try signed("real", at: 1)
        #expect(PoolBiteRelays.Inbox.isGenuine(real))
        let shouted = NostrEvent(
            id: real.id.uppercased(), pubkey: real.pubkey, kind: real.kind, createdAt: 1, tags: real.tags, content: real.content, sig: real.sig
        )
        #expect(!PoolBiteRelays.Inbox.isGenuine(shouted))
    }

    @Test func aRefusalAndSilenceArentAFinishedAnswer() async throws {
        let clip = try signed("one", at: 200)
        let refused = try await ask([frame(clip), "[\"CLOSED\",\"SUB\",\"error: busy\"]"], timeout: 30).answer
        #expect(!refused.finished)
        #expect(refused.events.map(\.id) == [clip.id], "what arrived still counts")
        let silent = try await ask([frame(clip)], timeout: 0.5).answer
        #expect(!silent.finished)
        #expect(silent.events.map(\.id) == [clip.id])
    }

    @Test func stoppingDoesntWaitForTheRelay() async throws {
        let started = Date()
        let asking = Task { try await ask([], timeout: 60) }
        try await Task.sleep(for: .milliseconds(300))
        asking.cancel()
        let answer = try? await asking.value.answer
        #expect(answer?.finished != true)
        #expect(Date().timeIntervalSince(started) < 10)
    }

    @Test func anAddressThatIsntARelayIsNoAnswer() async {
        let logins = RelayLogins(activeAccount: { nil })
        let answer = await PoolBiteRelays(pool: RelayConnectionPool(logins: logins), logins: logins).ask("https://a.example", [], 60)
        #expect(!answer.finished && answer.events.isEmpty)
    }
}
