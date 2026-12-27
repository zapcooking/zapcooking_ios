import AVFoundation
import Foundation
import Synchronization
import Testing
import UIKit
@testable import wisp

/// Getting a Bite's video ready and sending it. The servers are stubs in the app: nothing leaves the phone.
@Suite(.serialized)
struct BiteUploadTests {
    private static let videos = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Resources/video")
    private static let video = BiteUpload.Ready(bytes: Data("clip".utf8), mime: "video/mp4", seconds: 12.34, size: CGSize(width: 720, height: 1280))
    private static let hash = BlossomClient.sha256Hex(video.bytes)

    // MARK: - Getting it ready

    @Test func aVideoIsReadAndCleaned_andTheFileStaysAsItIs() async throws {
        let file = Self.videos.appendingPathComponent("gps-track.mov")
        let before = try Data(contentsOf: file)
        let ready = try await BiteUpload.prepare(file)
        #expect(ready.mime == "video/quicktime")
        #expect(ready.seconds > 0 && ready.size != nil)
        #expect(try ready.bytes == VideoLocationCleaner.clean(before))
        #expect(ready.bytes != before)
        #expect(try Data(contentsOf: file) == before)
        #expect(try await BiteUpload.prepare(Self.videos.appendingPathComponent("plain.mp4")).mime == "video/mp4")
    }

    @Test func aVideoThatCannotBeUsedIsRefused_withTheReason() async throws {
        let file = URL.temporaryDirectory.appendingPathComponent("bite-upload-\(UUID().uuidString).mp4")
        defer { try? FileManager.default.removeItem(at: file) }
        await #expect(throws: BiteUpload.Problem.missing) { try await BiteUpload.prepare(file) }

        // A WebM with an .mp4 name.
        try Data([0x1A, 0x45, 0xDF, 0xA3] + [UInt8](repeating: 0, count: 60)).write(to: file)
        await #expect(throws: BiteUpload.Problem.type) { try await BiteUpload.prepare(file) }
        try Data().write(to: file)
        await #expect(throws: BiteUpload.Problem.type) { try await BiteUpload.prepare(file) }
        try (Data([0, 0, 0, 16]) + Data("ftypisom".utf8) + Data(count: 4)).write(to: file)
        await #expect(throws: BiteUpload.Problem.unreadable) { try await BiteUpload.prepare(file) }

        // Read before, by the same URL. Takes no room: only its end is written.
        let large = try FileHandle(forWritingTo: file)
        try large.truncate(atOffset: UInt64(BiteUpload.mostBytes) + 1)
        try large.close()
        await #expect(throws: BiteUpload.Problem.size) { try await BiteUpload.prepare(file) }
    }

    @Test func theStillIsSmall_andTheRightWayUp() async throws {
        let still = try #require(await BiteUpload.still(of: Self.videos.appendingPathComponent("plain.mp4")))
        let size = try #require(UIImage(data: still)).size
        #expect(size.width > 0 && max(size.width, size.height) <= 720)
    }

    // MARK: - What the server says

    private func stored(_ answer: String) throws -> BiteDraft.Video {
        try BiteUpload.stored(Self.video, hash: Self.hash, answer: Data(answer.utf8))
    }

    @Test func theHashIsOnlyKeptWhenTheServerServesTheSameFile() throws {
        let same = try stored(#"{"url":"https://v.example/a.mp4","sha256":"\#(Self.hash.uppercased())","size":4,"type":"video/mp4"}"#)
        #expect(same == BiteDraft.Video(url: "https://v.example/a.mp4", mime: "video/mp4", size: 4, seconds: 12.34, width: 720, height: 1280, hash: Self.hash))
        let changed = try stored(#"{"url":"https://v.example/a.mp4","sha256":"\#(String(repeating: "b", count: 64))","size":9}"#)
        #expect(changed.hash == nil && changed.size == 9)
        let silent = try stored(#"{"url":"https://v.example/a.mov"}"#)
        #expect(silent.hash == nil && silent.size == 4 && silent.mime == "video/quicktime")
        #expect(try stored(#"{"url":"https://v.example/a","type":"text/html","size":0}"#).mime == "video/mp4")
    }

    @Test func anAnswerWithoutASafeAddressIsNotUsed() {
        for answer in ["", "[]", "{}", #"{"url":"http://v.example/a.mp4"}"#, #"{"url":"https://v.example/a.mp4 x"}"#, #"{"url":"https://"}"#, #"{"url":7}"#] {
            #expect(throws: BiteUpload.Failure.self) { try stored(answer) }
        }
    }

    private func session() -> URLSession {
        let settings = URLSessionConfiguration.ephemeral
        settings.protocolClasses = [BiteServerStub.self]
        return URLSession(configuration: settings)
    }

    private func upload(to servers: [String]) async throws -> BiteDraft.Video {
        try await BiteUpload.upload(Self.video, to: servers, authorization: "Nostr x", with: session()) { _ in }
    }

    @Test func theNextServerIsTried_andNeverOneWithoutHttps() async throws {
        BiteServerStub.reset(["full.test": (507, "{}"), "odd.test": (200, "hello"), "good.test": (200, #"{"url":"https://good.test/a.mp4"}"#)])
        let stored = try await upload(to: ["http://plain.test", "https://full.test", "https://odd.test/", "https://good.test/", "https://last.test"])
        #expect(stored.url == "https://good.test/a.mp4")
        #expect(BiteServerStub.asked == ["https://full.test/upload", "https://odd.test/upload", "https://good.test/upload"])
        #expect(BiteServerStub.headers.allSatisfy { $0["Authorization"] == "Nostr x" && $0["Content-Type"] == "video/mp4" })
    }

    @Test func itFailsWhenNoServerTakesIt() async {
        BiteServerStub.reset(["full.test": (507, "{}")])
        await #expect(throws: BiteUpload.Failure.self) { try await upload(to: ["https://full.test"]) }
        await #expect(throws: BiteUpload.Failure.self) { try await upload(to: ["http://plain.test"]) }
        await #expect(throws: BiteUpload.Failure.self) { try await upload(to: []) }
    }

    @Test func onlyAnAnswerIsTheServersFault() {
        #expect([BiteUpload.Failure.refused(413), .badAnswer, .noServer].allSatisfy { $0.isTheServers })
        #expect(![BiteUpload.Failure.stalled, .notSigned].contains { $0.isTheServers })
    }

    @Test func cancelledIsNotTheNextServersTurn() async {
        BiteServerStub.reset(["slow.test": (0, "")])
        let work = Task { try await upload(to: ["https://slow.test", "https://good.test"]) }
        for _ in 0..<400 where BiteServerStub.asked.isEmpty { try? await Task.sleep(for: .milliseconds(10)) }
        work.cancel()
        await #expect(throws: CancellationError.self) { try await work.value }
        #expect(BiteServerStub.asked == ["https://slow.test/upload"])
    }

    // MARK: - Taking long

    @Test func itOnlyStallsWhenNothingMoves_andTheServerGetsLongerToAnswer() {
        let parts = Mutex<[Double]>([])
        let watch = BiteUploadWatch { part in parts.withLock { $0.append(part) } }
        func wait(_ seconds: Int) { for _ in 0..<seconds { watch.tick() } }
        wait(29)
        #expect(!watch.isStalled)
        for sent in 1...3 {
            watch.moved(Int64(sent), of: 4)
            wait(29)
            #expect(!watch.isStalled)
        }
        wait(1)
        #expect(watch.isStalled)
        watch.moved(4, of: 4)
        wait(119)
        #expect(!watch.isStalled)
        wait(1)
        #expect(watch.isStalled)
        #expect(parts.withLock { $0 } == [0.25, 0.5, 0.75, 1])
    }

    @MainActor @Test func aCoverThatTakesLongIsLeftOut() async {
        #expect(await BiteUpload.within(60) { "https://v.example/a.jpg" } == "https://v.example/a.jpg")
        #expect(await BiteUpload.within(60) { nil } == nil)
        // Goes on after it's cancelled, as a signer app may.
        let (never, end) = AsyncStream.makeStream(of: Void.self)
        let late = await BiteUpload.within(0.05) {
            await Task.detached { for await _ in never {} }.value
            return "late"
        }
        end.finish()
        #expect(late == nil)
    }
}

/// Answers by host. Status 0 never answers, and any host it wasn't given is a 404.
private nonisolated final class BiteServerStub: URLProtocol, @unchecked Sendable {
    private struct State {
        var answers: [String: (Int, String)] = [:]
        var asked: [String] = []
        var headers: [[String: String]] = []
    }
    private static let state = Mutex(State())

    static func reset(_ answers: [String: (Int, String)]) { state.withLock { $0 = State(answers: answers) } }
    static var asked: [String] { state.withLock { $0.asked } }
    static var headers: [[String: String]] { state.withLock { $0.headers } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url else { return }
        let sent = request.allHTTPHeaderFields ?? [:]
        let (status, body) = Self.state.withLock {
            $0.asked.append(url.absoluteString)
            $0.headers.append(sent)
            return $0.answers[url.host() ?? ""] ?? (404, "")
        }
        guard status != 0, let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil) else { return }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}
