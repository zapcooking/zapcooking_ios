import AVFoundation
import Foundation
import Testing
@testable import wisp

/// Clips kept on the phone, and the player, against a made-up video server.
@Suite(.serialized)
@MainActor
struct BitePlayerTests {
    private final class BundleToken {}

    /// Answers with a real little video, and counts the requests.
    private nonisolated final class VideoServer: URLProtocol, @unchecked Sendable {
        struct Setup {
            var video = Data()
            var status = 200
            /// Ends the connection after this many bytes, once.
            var cutAfter: Int?
            /// What the server has from then on.
            var videoAfterCut: Data?
            /// Addresses that are never found.
            var missing = Set<String>()
            var statesLength = true
            var silent = false
            var ranges = true
            var tag: String? = "\"one\""
            /// Sends this much of a whole file, and the rest after `letGo`.
            var holdAfter: Int?
            /// The file changed: this is what a request for a part gets.
            var videoForParts: Data?
            var tagForParts: String?
            /// What each request's `Range` header said, by address.
            var asked: [String: [String?]] = [:]
        }

        private static let lock = NSLock()
        nonisolated(unsafe) private static var setup = Setup()

        static func reset(_ new: Setup) {
            lock.withLock {
                setup = new
                held = []
            }
        }
        static func change(_ change: (inout Setup) -> Void) { lock.withLock { change(&setup) } }
        nonisolated(unsafe) private static var held: [() -> Void] = []
        static func letGo() {
            let all = lock.withLock {
                setup.holdAfter = nil
                defer { held = [] }
                return held
            }
            all.forEach { $0() }
        }
        static func requests(_ url: String) -> [String?] { lock.withLock { setup.asked[url] ?? [] } }

        static var configuration: URLSessionConfiguration {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [VideoServer.self]
            return configuration
        }

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func stopLoading() {}

        override func startLoading() {
            let range = request.value(forHTTPHeaderField: "Range")
            let (setup, cut) = Self.lock.withLock {
                Self.setup.asked[request.url!.absoluteString, default: []].append(range)
                let now = Self.setup
                Self.setup.cutAfter = nil
                if now.cutAfter != nil, let new = now.videoAfterCut { Self.setup.video = new }
                return (now, now.cutAfter)
            }
            if setup.silent { return }
            let from = setup.ranges ? range.flatMap { Int($0.dropFirst("bytes=".count).dropLast()) } ?? 0 : 0
            let video = from > 0 ? setup.videoForParts ?? setup.video : setup.video
            let body = video.dropFirst(from)
            var headers = ["Content-Type": "video/mp4"]
            headers["ETag"] = from > 0 ? setup.tagForParts ?? setup.tag : setup.tag
            if setup.statesLength { headers["Content-Length"] = "\(body.count)" }
            if from > 0 { headers["Content-Range"] = "bytes \(from)-\(video.count - 1)/\(video.count)" }
            let known = setup.missing.contains(request.url!.absoluteString) ? 404 : setup.status
            let status = known == 200 && from > 0 ? 206 : known
            let answer = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: headers)!
            client?.urlProtocol(self, didReceive: answer, cacheStoragePolicy: .notAllowed)
            if let cut {
                client?.urlProtocol(self, didLoad: Data(body.prefix(cut)))
                // Said at once, the part before it would be thrown away.
                DispatchQueue.global().asyncAfter(deadline: .now() + 0.1) { [self] in
                    client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
                }
            } else if let hold = setup.holdAfter, from == 0 {
                client?.urlProtocol(self, didLoad: Data(body.prefix(hold)))
                let rest = Data(body.dropFirst(hold))
                Self.lock.withLock {
                    Self.held.append { [self] in
                        client?.urlProtocol(self, didLoad: rest)
                        client?.urlProtocolDidFinishLoading(self)
                    }
                }
            } else {
                client?.urlProtocol(self, didLoad: Data(body))
                client?.urlProtocolDidFinishLoading(self)
            }
        }
    }

    private let folder = URL.temporaryDirectory.appending(path: "bites-\(UUID().uuidString)")
    private let video: Data

    init() throws {
        let bundle = Bundle(for: BundleToken.self)
        let url = try #require(
            bundle.url(forResource: "plain", withExtension: "mp4", subdirectory: "video") ?? bundle.url(forResource: "plain", withExtension: "mp4")
        )
        video = try Data(contentsOf: url)
        VideoServer.reset(.init(video: video))
    }

    private func store(_ limits: BiteStore.Limits = .init()) -> BiteStore {
        BiteStore(folder: folder, limits: limits, configuration: VideoServer.configuration, retryAfter: 0.05)
    }

    private func variant(_ name: String = "a") -> BiteVideo.Variant { .init(url: address(name), mime: "video/mp4") }
    private func address(_ name: String) -> String { "https://v.example/\(name).mp4" }

    private func clip(_ slots: String...) throws -> BiteVideo {
        try #require(BiteVideo(NostrEvent(id: "", pubkey: "", kind: 22, createdAt: 0, tags: [["imeta"] + slots], content: "", sig: "")))
    }

    private var files: [String] { (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [] }

    private func eventually(_ seconds: Double = 5, _ done: () -> Bool) async -> Bool {
        for _ in 0..<Int(seconds / 0.02) {
            if done() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return done()
    }

    // MARK: - Clips on the phone

    @Test func aClipIsDownloadedOnce_andThenComesFromThePhone() async throws {
        let store = store()
        let first = try #require(store.clip(variant()))
        #expect(try await first.asset.load(.isPlayable))
        #expect(await eventually { files.count == 1 && files[0].hasSuffix(".mp4") })
        #expect(try Data(contentsOf: store.file(for: variant())) == video)
        first.cancel()

        let again = try #require(store.clip(variant()))
        #expect(again.asset.url.isFileURL)
        #expect(try await again.asset.load(.isPlayable))
        // Also after a restart.
        #expect(try #require(self.store().clip(variant())).asset.url.isFileURL)
        #expect(VideoServer.requests(address("a")).count == 1)
    }

    @Test func aLostConnectionGoesOnFromTheSamePlace() async throws {
        VideoServer.change { $0.cutAfter = 1000 }
        let store = store()
        let clip = try #require(store.clip(variant()))
        #expect(try await clip.asset.load(.isPlayable))
        #expect(await eventually { files.first?.hasSuffix(".mp4") == true })
        #expect(try Data(contentsOf: store.file(for: variant())) == video)
        #expect(VideoServer.requests(address("a")) == [nil, "bytes=1000-"])
    }

    // MARK: - Where the index is

    /// The test video has its index at the end. Here it is with the index in front.
    private var indexFirst: Data {
        let index = video[indexStart...], media = video[28..<indexStart]
        // The one place in it that says where the pictures begin: 44 bytes in.
        let place = index.range(of: Data("stco".utf8))!.upperBound + 8
        let moved = withUnsafeBytes(of: UInt32(44 + index.count).bigEndian) { Data($0) }
        return video[..<28] + index[..<place] + moved + index[(place + 4)...] + media
    }

    private let indexStart = 1264

    /// The same video with more after the pictures, so its index is far from the beginning, and
    /// not at the start of a block.
    private var large: Data {
        let more = 200_000
        var all = Data(video[..<28])
        all += withUnsafeBytes(of: UInt32(indexStart - 28 + more).bigEndian) { Data($0) }
        all += video[32..<indexStart]
        all += Data(count: more)
        all += video[indexStart...]
        return all
    }
    /// From the start of the 64 KB block that has the index.
    private let indexRange = "bytes=196608-"

    @Test func anIndexAtTheEndIsFetchedFirst() async throws {
        let video = large
        VideoServer.change {
            $0.video = video
            $0.holdAfter = 600
        }
        let store = store()
        let clip = try #require(store.clip(variant()))
        #expect(try await clip.asset.load(.isPlayable))
        #expect(clip.index == .here)
        // That was with only the beginning of the file, and its end.
        #expect(files.first?.hasSuffix(".part") == true)
        VideoServer.letGo()
        #expect(await eventually { files.first?.hasSuffix(".mp4") == true })
        #expect(try Data(contentsOf: store.file(for: variant())) == video)
        #expect(VideoServer.requests(address("a")) == [nil, indexRange])
    }

    @Test func anIndexInFrontNeedsNoSecondRequest() async throws {
        let front = indexFirst
        VideoServer.change {
            $0.video = front
            $0.holdAfter = front.count - 100
        }
        let store = store()
        let clip = try #require(store.clip(variant()))
        #expect(try await clip.asset.load(.isPlayable))
        #expect(clip.index == .here)
        VideoServer.letGo()
        #expect(await eventually { files.first?.hasSuffix(".mp4") == true })
        #expect(try Data(contentsOf: store.file(for: variant())) == front)
        #expect(VideoServer.requests(address("a")) == [nil])
    }

    @Test func aServerWithoutPartsSendsTheIndexLast() async throws {
        let video = large
        VideoServer.change {
            $0.video = video
            $0.holdAfter = 600
            $0.ranges = false
        }
        let store = store()
        let clip = try #require(store.clip(variant()))
        #expect(await eventually { VideoServer.requests(address("a")).count == 2 })
        // Long enough for another try, if there were one.
        try await Task.sleep(for: .milliseconds(300))
        #expect(clip.index == .coming)
        VideoServer.letGo()
        #expect(await eventually { clip.index == .here })
        #expect(try await clip.asset.load(.isPlayable))
        #expect(try Data(contentsOf: store.file(for: variant())) == video)
        #expect(VideoServer.requests(address("a")) == [nil, indexRange])
    }

    @Test(arguments: [true, false]) func theEndOfAnotherFileIsntUsed(_ sameLength: Bool) async throws {
        let video = large
        let changed = sameLength ? video : video + [0]
        VideoServer.change {
            $0.video = video
            $0.holdAfter = 600
            $0.videoForParts = changed
            if sameLength { $0.tagForParts = "\"two\"" }
        }
        let store = store()
        let clip = try #require(store.clip(variant()))
        #expect(await eventually { VideoServer.requests(address("a")).count == 2 })
        try await Task.sleep(for: .milliseconds(300))
        #expect(clip.index == .coming)
        VideoServer.letGo()
        #expect(await eventually { clip.index == .here })
        #expect(try Data(contentsOf: store.file(for: variant())) == video)
        #expect(VideoServer.requests(address("a")).count == 2)
    }

    @Test func aChangeTheServerDidntTellIsFound_andNothingIsKept() async throws {
        let video = large
        var changed = video
        changed[video.count - 1] ^= 1
        VideoServer.change {
            $0.video = video
            $0.holdAfter = 600
            $0.tag = nil
            $0.videoForParts = changed
        }
        let clip = try #require(store().clip(variant()))
        #expect(await eventually { clip.index == .here })
        VideoServer.letGo()
        #expect(await eventually { clip.index == .never })
        #expect(await eventually { files.isEmpty })
    }

    @Test func aServerThatStartsOverIsFollowed_unlessTheVideoChanged() async throws {
        VideoServer.change {
            $0.cutAfter = 1000
            $0.ranges = false
        }
        let store = store()
        let clip = try #require(store.clip(variant()))
        #expect(await eventually { files.first?.hasSuffix(".mp4") == true })
        #expect(try Data(contentsOf: store.file(for: variant())) == video)
        clip.cancel()

        let changed = video + [0]
        VideoServer.change {
            $0.cutAfter = 1000
            $0.videoAfterCut = changed
        }
        let other = try #require(store.clip(variant("b")))
        #expect(await eventually { files.count == 1 && VideoServer.requests(address("b")).count == 2 })
        #expect((try? await other.asset.load(.isPlayable)) != true)
    }

    @Test func aVideoOfUnknownLengthIsKeptToo() async throws {
        VideoServer.change { $0.statesLength = false }
        let store = store()
        let clip = try #require(store.clip(variant()))
        #expect(try await clip.asset.load(.isPlayable))
        #expect(await eventually { files.first?.hasSuffix(".mp4") == true })
    }

    @Test func leavingEndsTheDownload_andKeepsNothing() async throws {
        VideoServer.change { $0.silent = true }
        let clip = try #require(store().clip(variant()))
        #expect(files.count == 1)
        clip.cancel()
        #expect(await eventually { files.isEmpty })
    }

    @Test func whatACloseLeftBehindIsRemoved() throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data([1]).write(to: folder.appending(path: "x.part"))
        try Data([1]).write(to: folder.appending(path: "x.mp4"))
        _ = store()
        #expect(files == ["x.mp4"])
    }

    @Test func theClipsUsedLongestAgoGoWhenItsFull() async throws {
        // Room for two.
        let store = store(.init(total: video.count * 2 + 100, clip: video.count))
        func save(_ name: String) async throws {
            let clip = try #require(store.clip(variant(name)))
            #expect(await eventually { FileManager.default.fileExists(atPath: store.file(for: variant(name)).path) })
            clip.cancel()
            try await Task.sleep(for: .milliseconds(50))
        }
        try await save("a")
        try await save("b")
        // Watched again, so b is the older one now.
        _ = store.clip(variant("a"))
        try await Task.sleep(for: .milliseconds(50))
        try await save("c")
        #expect(await eventually { files.count == 2 })
        #expect(Set(files) == Set(["a", "c"].map { store.file(for: variant($0)).lastPathComponent }))
    }

    @Test(arguments: [true, false]) func aVideoThatIsTooLargeIsntKept(_ statesLength: Bool) async throws {
        VideoServer.change {
            $0.statesLength = statesLength
            // A stated size is enough: it isn't downloaded first.
            if statesLength { $0.cutAfter = 10 }
        }
        let clip = try #require(store(.init(total: 1 << 20, clip: video.count - 1)).clip(variant()))
        #expect((try? await clip.asset.load(.isPlayable)) != true)
        #expect(await eventually { files.isEmpty })
        #expect(VideoServer.requests(address("a")).count == 1)
    }

    @Test func anEmptyAnswerIsntKept() async throws {
        VideoServer.change { $0.video = Data() }
        let clip = try #require(store().clip(variant()))
        #expect((try? await clip.asset.load(.isPlayable)) != true)
        #expect(await eventually { files.isEmpty })
    }

    @Test func aFullLogoutEmptiesTheFolder_andClipsStillPlayAfter() async throws {
        let store = store()
        let first = try #require(store.clip(variant()))
        #expect(await eventually { files.first?.hasSuffix(".mp4") == true })
        first.cancel()
        VideoServer.change { $0.silent = true }
        _ = store.clip(variant("b"))
        store.clear()
        #expect(files.isEmpty)
        VideoServer.change { $0.silent = false }
        // Also when the system took the folder itself.
        try FileManager.default.removeItem(at: folder)
        let again = try #require(store.clip(variant()))
        #expect(try await again.asset.load(.isPlayable))
        #expect(await eventually { files.first?.hasSuffix(".mp4") == true })
    }

    @Test func whenNoFileCanBeMadeTheSystemStreamsTheClip() throws {
        // A file where the folder should be.
        try Data([1]).write(to: folder)
        let clip = try #require(store().clip(variant()))
        #expect(clip.asset.url.absoluteString == address("a"))
    }

    @Test func onlySecureAddressesAreOpened() {
        #expect(store().clip(.init(url: "http://v.example/a.mp4", mime: "video/mp4")) == nil)
        #expect(store().clip(.init(url: "file:///etc/hosts", mime: "video/mp4")) == nil)
    }

    // MARK: - The player

    private final class Skips { var count = 0 }

    private nonisolated final class Opened: @unchecked Sendable {
        private let lock = NSLock()
        private var all: [String] = []
        var urls: [String] { lock.withLock { all } }
        func add(_ url: String) { lock.withLock { all.append(url) } }
    }

    private func player(_ video: BiteVideo, _ skips: Skips) -> BitePlayer {
        BitePlayer(
            video, store: store(), timing: .init(giveUp: 0.6, offlineNotice: 0.1, retry: 0.2, stall: 0.1)
        ) { skips.count += 1 }
    }

    private let watching = BitePlayer.Wish(active: true, load: true, play: true)

    @Test func aClipLoopsOnOneDownload() async throws {
        let skips = Skips()
        let player = player(try clip("url \(address("a"))"), skips)
        defer { player.close() }
        player.update(watching)
        #expect(await eventually { player.isPlaying })
        let item = try #require(player.player.currentItem)
        #expect(player.size.width > 0)
        // Longer than the clip, several times over.
        var restarts = 0
        var last = 0.0
        #expect(await eventually(20) {
            let now = item.currentTime().seconds
            if now < last { restarts += 1 }
            last = now
            return restarts >= 3
        })
        #expect(player.player.currentItem === item)
        #expect(VideoServer.requests(address("a")).count == 1)
        #expect(skips.count == 0)
    }

    @Test func theNextClipLoadsButDoesntPlay() async throws {
        let player = player(try clip("url \(address("a"))"), Skips())
        defer { player.close() }
        player.update(.init(active: false, load: true, play: true))
        #expect(await eventually { player.player.currentItem?.status == .readyToPlay })
        #expect(player.player.rate == 0 && !player.isStalled)
        #expect(player.player.isMuted)
        player.update(watching)
        #expect(await eventually { player.isPlaying })
        player.update(.init(active: true, load: true, play: false))
        #expect(await eventually { !player.isPlaying })
        #expect(player.player.rate == 0)
    }

    @Test func nothingIsAskedForBeforeItsWanted() async throws {
        let player = player(try clip("url \(address("a"))"), Skips())
        player.update(.init(active: true, load: false, play: false))
        try await Task.sleep(for: .milliseconds(200))
        #expect(VideoServer.requests(address("a")).isEmpty)
        #expect(files.isEmpty)
    }

    @Test func theSecondAddressIsTried() async throws {
        let skips = Skips()
        let player = player(try clip("url https://v.example/broken", "m video/mp4", "fallback \(address("a"))"), skips)
        defer { player.close() }
        VideoServer.change { $0.missing = ["https://v.example/broken"] }
        player.update(watching)
        #expect(await eventually { player.isPlaying })
        #expect(VideoServer.requests("https://v.example/broken").count == 1)
        #expect(skips.count == 0)
    }

    @Test func aBrokenClipIsSkippedOnce_andOnlyWhenItsOnScreen() async throws {
        VideoServer.change { $0.status = 404 }
        let skips = Skips()
        let player = player(try clip("url \(address("a"))"), skips)
        defer { player.close() }
        player.update(.init(active: false, load: true, play: true))
        #expect(await eventually { !VideoServer.requests(address("a")).isEmpty })
        try await Task.sleep(for: .milliseconds(500))
        #expect(skips.count == 0)
        player.update(watching)
        #expect(await eventually { skips.count == 1 })
        var loud = watching
        loud.muted = false
        player.update(loud)
        try await Task.sleep(for: .milliseconds(500))
        #expect(skips.count == 1)
    }

    @Test func aClipThatSendsNothingShowsItsLoading_andIsSkipped() async throws {
        VideoServer.change { $0.silent = true }
        let skips = Skips()
        let player = player(try clip("url \(address("a"))"), skips)
        defer { player.close() }
        player.update(watching)
        #expect(await eventually { player.isStalled })
        #expect(skips.count == 0)
        #expect(await eventually { skips.count == 1 })
    }

    @Test func offlineNothingIsSkipped_andItLoadsOnceTheConnectionIsBack() async throws {
        VideoServer.change { $0.status = 404 }
        let skips = Skips()
        let player = player(try clip("url \(address("a"))"), skips)
        defer { player.close() }
        var offline = watching
        offline.online = false
        player.update(offline)
        #expect(await eventually { !VideoServer.requests(address("a")).isEmpty })
        try await Task.sleep(for: .milliseconds(800))
        #expect(skips.count == 0)
        VideoServer.change { $0.status = 200 }
        player.update(watching)
        #expect(await eventually { player.isPlaying })
        #expect(skips.count == 0)
    }

    @Test func aClipThatHasPlayedIsTriedAgain_notSkipped() async throws {
        let skips = Skips()
        let player = player(try clip("url \(address("a"))"), skips)
        defer { player.close() }
        player.update(watching)
        #expect(await eventually { player.isPlaying })
        let item = try #require(player.player.currentItem)
        NotificationCenter.default.post(name: AVPlayerItem.failedToPlayToEndTimeNotification, object: item)
        #expect(await eventually { player.isPlaying && player.player.currentItem.map { $0 !== item } == true })
        #expect(skips.count == 0)
    }

    @Test(arguments: [true, false]) func aClipThatsStillComingIsntSkipped_whenTheSystemStopsWaiting(_ comes: Bool) async throws {
        let video = large
        VideoServer.change {
            $0.video = video
            $0.holdAfter = 600
            $0.ranges = false
        }
        let skips = Skips()
        let player = BitePlayer(
            try clip("url \(address("a"))"), store: store(), timing: .init(giveUp: comes ? 60 : 0.6, offlineNotice: 0.1, look: 0.02)
        ) { skips.count += 1 }
        defer { player.close() }
        player.update(watching)
        #expect(await eventually { VideoServer.requests(address("a")).count == 2 })
        let item = try #require(player.player.currentItem)
        // The system says this after about 18 seconds without the index.
        NotificationCenter.default.post(name: AVPlayerItem.failedToPlayToEndTimeNotification, object: item)
        #expect(player.player.currentItem == nil)
        #expect(await eventually { player.isStalled })
        guard comes else {
            #expect(await eventually { skips.count == 1 })
            return
        }
        try await Task.sleep(for: .milliseconds(300))
        #expect(skips.count == 0)
        VideoServer.letGo()
        #expect(await eventually { player.isPlaying })
        #expect(skips.count == 0)
        // It's still the first download.
        #expect(VideoServer.requests(address("a")) == [nil, indexRange])
    }

    @Test func aFileThatIsntAVideoIsSkipped() async throws {
        VideoServer.change { $0.video = Data(repeating: 7, count: 5000) }
        let skips = Skips()
        let player = player(try clip("url \(address("a"))"), skips)
        defer { player.close() }
        player.update(watching)
        #expect(await eventually { skips.count == 1 })
        // Fixed at the server, it can be downloaded again.
        #expect(await eventually { files.isEmpty })
    }

    @Test func onAFullPhoneTheClipIsStreamed_notSkipped() async throws {
        let skips = Skips()
        let full = BiteStore(folder: folder, configuration: VideoServer.configuration, retryAfter: 0.05) { _, _ in
            throw CocoaError(.fileWriteOutOfSpace)
        }
        let player = BitePlayer(try clip("url \(address("a"))"), store: full, timing: .init(giveUp: 60, offlineNotice: 60)) { skips.count += 1 }
        defer { player.close() }
        // Every video it's given: the system fails this made-up address almost at once.
        let opened = Opened()
        let watch = player.player.observe(\.currentItem) { player, _ in
            if let url = (player.currentItem?.asset as? AVURLAsset)?.url.absoluteString { opened.add(url) }
        }
        defer { watch.invalidate() }
        player.update(watching)
        let remote = address("a")
        #expect(await eventually { opened.urls.contains(remote) })
        #expect(skips.count == 0 && files.isEmpty)
    }

    @Test func comingBackToAClipThatWasLoadingShowsItsLoading() async throws {
        VideoServer.change { $0.silent = true }
        let player = player(try clip("url \(address("a"))"), Skips())
        defer { player.close() }
        player.update(watching)
        player.close()
        player.update(watching)
        #expect(await eventually { player.isStalled })
    }

    @Test func closingLetsGoOfEverything() async throws {
        weak var gone: BitePlayer?
        do {
            let player = player(try clip("url \(address("a"))"), Skips())
            gone = player
            player.update(watching)
            #expect(await eventually { player.isPlaying })
            player.close()
            #expect(player.player.currentItem == nil && !player.isStalled)
        }
        #expect(await eventually { gone == nil })
    }
}
