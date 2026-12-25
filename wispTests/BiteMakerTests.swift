import Foundation
import Testing
@testable import wisp

/// What the camera screens go by. The camera itself needs a real phone.
@MainActor
struct BiteMakerTests {
    private let folder = URL.temporaryDirectory.appendingPathComponent("bite-maker-\(UUID().uuidString)")

    /// Puts shots together when told to, and says which.
    private nonisolated final class Joiner: @unchecked Sendable {
        private let lock = NSLock()
        private var calls: [[String]] = []
        private var fails = false
        private var wait = 0.0

        var asked: [[String]] { lock.withLock { calls } }
        func set(fails: Bool = false, wait: Double = 0) { lock.withLock { (self.fails, self.wait) = (fails, wait) } }

        func join(_ shots: [URL], _ file: URL) async throws {
            let (fails, wait) = lock.withLock {
                calls.append(shots.map(\.lastPathComponent))
                return (self.fails, self.wait)
            }
            try await Task.sleep(for: .seconds(wait))
            if fails { throw CocoaError(.fileWriteUnknown) }
            try Data("clip".utf8).write(to: file)
        }
    }

    private let joiner = Joiner()

    private func saved(_ lengths: [Double]) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for (index, length) in lengths.enumerated() { try Data("\(length)".utf8).write(to: folder.appendingPathComponent("\(index + 1).mov")) }
    }

    private func opened(room: Int64? = 1_000_000_000, slowAfter: Duration = .seconds(60), asksFor: Duration = .seconds(60)) -> BiteMaker {
        let shared = joiner
        return BiteMaker(folder: folder, slowAfter: slowAfter, asksFor: asksFor, length: { file in
            (try? Data(contentsOf: file)).flatMap { Double(String(decoding: $0, as: UTF8.self)) }
        }, room: { room }, join: { try await shared.join($0, $1) })
    }

    private func eventually(_ done: () -> Bool) async -> Bool {
        for _ in 0..<400 {
            if done() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return false
    }

    private func files() -> [String] { ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted() }

    @Test func theShotsOfLastTimeAreThere_andBecomeOneClip() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        try saved([4, 3])
        #expect(BiteShots.isWaiting(in: folder))
        let maker = opened()
        await maker.open()
        #expect(maker.screen == .camera)
        #expect(maker.shots.map(\.seconds) == [4, 3])
        maker.preview()
        #expect(maker.screen == .preview)
        #expect(await eventually { maker.clip != .making })
        #expect(maker.clip == .ready(folder.appendingPathComponent("bite.mp4")))
        #expect(joiner.asked == [["1.mov", "2.mov"]])
    }

    @Test func lessThanASecondCantGoOn() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        try saved([0.6])
        let maker = opened()
        await maker.open()
        maker.preview()
        #expect(!maker.canGoOn)
        #expect(maker.screen == .camera)
        #expect(joiner.asked.isEmpty)
    }

    @Test func goingBackKeepsEveryShot_andTheNextClipHasWhatIsLeftThen() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        try saved([4, 3])
        let maker = opened()
        await maker.open()
        maker.preview()
        #expect(await eventually { maker.clip != .making })
        maker.back()
        #expect(maker.screen == .camera)
        #expect(maker.shots.count == 2)
        maker.deleteLastShot()
        maker.deleteLastShot()
        maker.preview()
        #expect(maker.clip == .making)
        #expect(await eventually { maker.clip != .making })
        #expect(joiner.asked == [["1.mov", "2.mov"], ["1.mov"]])
    }

    /// Back and forth while it was being made: the older one doesn't count, and never writes at the same time.
    @Test func onlyTheNewestClipCounts() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        try saved([4, 3])
        joiner.set(wait: 30)
        let maker = opened()
        await maker.open()
        maker.preview()
        #expect(await eventually { joiner.asked.count == 1 })
        maker.back()
        joiner.set()
        maker.preview()
        #expect(await eventually { maker.clip != .making })
        #expect(maker.clip == .ready(folder.appendingPathComponent("bite.mp4")))
        #expect(joiner.asked.count == 2)
    }

    @Test func whenItFailsTheShotsStay_andItCanBeTriedAgain() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        try saved([4])
        joiner.set(fails: true)
        let maker = opened()
        await maker.open()
        maker.preview()
        #expect(await eventually { maker.clip == .failed })
        #expect(maker.shots.count == 1)
        joiner.set()
        maker.make()
        #expect(await eventually { maker.clip == .ready(folder.appendingPathComponent("bite.mp4")) })
    }

    @Test func itSaysWhenMakingTheClipTakesLong() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        try saved([4])
        joiner.set(wait: 1)
        let maker = opened(slowAfter: .milliseconds(50))
        await maker.open()
        maker.preview()
        #expect(!maker.isSlow)
        #expect(await eventually { maker.isSlow && maker.clip == .making })
        #expect(await eventually { maker.clip != .making })
    }

    @Test func deletingTheLastShotTakesTwoTaps_soonAfterEachOther() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        try saved([4, 3])
        let maker = opened(asksFor: .milliseconds(100))
        await maker.open()
        maker.deleteLastShot()
        #expect(maker.isDeleting)
        #expect(maker.shots.count == 2)
        #expect(await eventually { !maker.isDeleting })
        maker.deleteLastShot()
        #expect(maker.shots.count == 2)
        maker.deleteLastShot()
        #expect(maker.shots.map(\.seconds) == [4])
        #expect(!maker.isDeleting)
        #expect(files() == ["1.mov"])
    }

    @Test func aFullPhoneIsKnownBeforeAShot() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        for (room, full) in [(Int64(99_000_000), true), (100_000_000, false)] {
            let maker = opened(room: room)
            await maker.open()
            maker.lookForRoom()
            #expect(maker.isPhoneFull == full)
        }
        // A phone that doesn't say may still record.
        let unknown = opened(room: nil)
        await unknown.open()
        unknown.lookForRoom()
        #expect(!unknown.isPhoneFull)
    }

    @Test func leavingKeepsTheShots_andDiscardingLeavesNothing() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        try saved([4, 3])
        let first = opened()
        await first.open()
        #expect(await first.close())
        #expect(await !first.close())
        #expect(BiteShots.isWaiting(in: folder))

        let second = opened()
        await second.open()
        second.preview()
        #expect(await eventually { second.clip != .making })
        #expect(await second.discard())
        #expect(files().isEmpty)
        #expect(!BiteShots.isWaiting(in: folder))
    }


    @Test func aFinishedClipAloneIsNothingToComeBackTo() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        #expect(!BiteShots.isWaiting(in: folder))
        try saved([])
        try Data("clip".utf8).write(to: folder.appendingPathComponent("bite.mp4"))
        #expect(!BiteShots.isWaiting(in: folder))
    }

    @Test func aFolderThatCantBeMadeIsSaid_andCanBeTriedAgain() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        // A file where the folder has to be.
        try Data("x".utf8).write(to: folder)
        let maker = opened()
        await maker.open()
        #expect(maker.screen == .unread)
        try FileManager.default.removeItem(at: folder)
        await maker.open()
        #expect(maker.screen == .camera)
    }

    // MARK: - The record button

    private func after(_ seconds: Double) -> Date { Date(timeIntervalSince1970: 1000 + seconds) }

    @Test func holdingRecordsUntilLetGo() {
        var press = BitePress()
        #expect(press.down(at: after(0), recording: false) == .start)
        #expect(press.up(at: after(2)) == .end)
        #expect(press.lost() == nil)
    }

    @Test func aTapRecordsUntilTheNextTap() {
        var press = BitePress()
        #expect(press.down(at: after(0), recording: false) == .start)
        #expect(press.up(at: after(0.2)) == nil)
        #expect(press.down(at: after(5), recording: true) == .end)
        #expect(press.up(at: after(5.1)) == nil)
    }

    @Test func aTouchTheSystemTookEndsTheShot() {
        var press = BitePress()
        #expect(press.down(at: after(0), recording: false) == .start)
        #expect(press.lost() == .end)
        #expect(press.up(at: after(0.1)) == nil)
    }
}
