import Foundation
import Testing
import UIKit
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

    // MARK: - Shots that can't be read

    private func put(_ words: String, _ name: String) throws { try Data(words.utf8).write(to: folder.appendingPathComponent(name)) }

    @Test func aShotThatCantBeReadIsSaid_andDiscardingItKeepsTheOthers() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        try saved([4, 3, 2])
        try put("broken", "2.mov")
        let maker = opened()
        await maker.open()
        #expect(maker.screen == .unread)
        #expect(maker.canDiscardUnread)
        #expect(files() == ["1.mov", "2.mov", "3.mov"])
        // Trying again and leaving delete nothing.
        await maker.open()
        #expect(maker.screen == .unread)
        #expect(files().count == 3)
        #expect(maker.discardUnread())
        #expect(maker.screen == .camera)
        #expect(maker.shots.map(\.seconds) == [4, 2])
        #expect(files() == ["1.mov", "3.mov"])
    }

    @Test func leavingWithoutAnAnswerKeepsTheUnreadableShot_andItMayBeReadableLater() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        try saved([])
        try put("broken", "1.mov")
        let first = opened()
        await first.open()
        #expect(await first.close())
        #expect(files() == ["1.mov"])
        #expect(BiteShots.isWaiting(in: folder))
        try put("4", "1.mov")
        let second = opened()
        await second.open()
        #expect(second.screen == .camera)
        #expect(second.shots.map(\.seconds) == [4])
    }

    /// The app was closed during or right after a shot.
    @Test func aLeftoverRecordingAloneIsSomethingToComeBackTo() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        try saved([])
        try put("4", "recording.mov")
        #expect(BiteShots.isWaiting(in: folder))
        let whole = opened()
        await whole.open()
        #expect(whole.screen == .camera)
        #expect(whole.shots.map(\.seconds) == [4])
        #expect(await whole.discard())

        try put("half", "recording.mov")
        #expect(BiteShots.isWaiting(in: folder))
        let half = opened()
        await half.open()
        #expect(half.screen == .unread)
        #expect(files() == ["recording.mov"])
        #expect(half.discardUnread())
        #expect(half.screen == .camera)
        #expect(!BiteShots.isWaiting(in: folder))
    }

    /// The cook was told that it didn't record, so it may not come back as a Bite that can't be opened.
    @Test func aShotThatDidntRecordIsGoneAfterLeaving_andOneThatDidIsKept() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        for (words, left) in [("half", [String]()), ("4", ["1.mov"])] {
            let maker = opened()
            await maker.open()
            try put(words, "recording.mov")
            #expect(await maker.close())
            #expect(files() == left)
        }
    }

    // MARK: - Turning

    @Test func theCameraStaysUpright_andTheRestTurnsAsBefore() {
        #expect(ScreenTurn.allowed(isPad: false, staysUpright: true) == .portrait)
        #expect(ScreenTurn.allowed(isPad: false, staysUpright: false) == .allButUpsideDown)
        #expect(ScreenTurn.allowed(isPad: true, staysUpright: false) == .all)
    }

    // MARK: - The record button

    private func after(_ seconds: Double) -> Date { Date(timeIntervalSince1970: 1000 + seconds) }

    @Test func holdingRecordsUntilLetGo() {
        var press = BitePress()
        #expect(press.down(at: after(0), .ready) == .start)
        #expect(press.up(at: after(2)) == .end)
        #expect(press.lost() == nil)
    }

    @Test func aTapRecordsUntilTheNextTap() {
        var press = BitePress()
        #expect(press.down(at: after(0), .ready) == .start)
        #expect(press.up(at: after(0.2)) == nil)
        #expect(press.down(at: after(5), .recording) == .end)
        #expect(press.up(at: after(5.1)) == nil)
    }

    /// The screen hears that the finger is gone after it was lifted, and hears of every move.
    @Test func aMovingFingerCountsOnce_andOneThatWasLiftedIsntTakenAway() {
        var press = BitePress()
        #expect(press.down(at: after(0), .ready) == .start)
        #expect(press.down(at: after(0.05), .recording) == nil)
        #expect(press.up(at: after(0.1)) == nil)
        #expect(press.lost() == nil)
        #expect(press.down(at: after(5), .recording) == .end)
        #expect(press.down(at: after(5.1), .waiting) == nil)
        #expect(press.ready() == nil)
        #expect(press.down(at: after(5.2), .ready) == nil)
        #expect(press.up(at: after(5.3)) == nil)
        #expect(press.lost() == nil)
        #expect(press.down(at: after(6), .ready) == .start)
    }

    @Test func aTouchTheSystemTookEndsTheShot() {
        var press = BitePress()
        #expect(press.down(at: after(0), .ready) == .start)
        #expect(press.lost() == .end)
        #expect(press.up(at: after(0.1)) == nil)
    }

    /// Held again while the last shot was still being saved.
    @Test func aFingerThatIsStillDownStartsTheShotOnceTheButtonIsReady() {
        var press = BitePress()
        #expect(press.down(at: after(0), .waiting) == nil)
        #expect(press.ready() == .start)
        #expect(press.ready() == nil)
        #expect(press.up(at: after(2)) == .end)
    }

    @Test func aFingerThatWasLiftedBeforeThatStartsNothing() {
        var press = BitePress()
        #expect(press.down(at: after(0), .waiting) == nil)
        #expect(press.up(at: after(1)) == nil)
        #expect(press.ready() == nil)
        #expect(press.down(at: after(2), .waiting) == nil)
        #expect(press.lost() == nil)
        #expect(press.ready() == nil)
    }

    /// Its finger is still down when the shot has been saved.
    @Test func theTapThatEndsAShotDoesntStartTheNext() {
        var press = BitePress()
        #expect(press.down(at: after(0), .recording) == .end)
        #expect(press.ready() == nil)
        #expect(press.up(at: after(1)) == nil)
    }

    @Test func theButtonIsntReadyWhileAShotIsSaved() {
        #expect(BitePress.Button(canRecord: true, isRecording: false, isSaving: false) == .ready)
        #expect(BitePress.Button(canRecord: false, isRecording: true, isSaving: false) == .recording)
        #expect(BitePress.Button(canRecord: false, isRecording: true, isSaving: true) == .waiting)
        #expect(BitePress.Button(canRecord: false, isRecording: false, isSaving: false) == .waiting)
    }
}
