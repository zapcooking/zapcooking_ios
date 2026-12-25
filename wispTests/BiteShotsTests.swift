import AVFoundation
import Testing
@testable import wisp

struct BiteShotsTests {
    private let root = URL.temporaryDirectory.appendingPathComponent("bite-shots-\(UUID().uuidString)")

    private func open(_ account: String = "a", unreadable: String? = nil) async throws -> BiteShots {
        try await BiteShots(folder: BiteShots.folder(for: account, in: root)) { $0.lastPathComponent == unreadable ? nil : 4 }
    }

    private func record(_ shots: inout BiteShots, _ words: String, seconds: Double = 4) throws {
        try Data(words.utf8).write(to: shots.inProgress)
        try shots.keep(seconds: seconds)
    }

    private func words(_ shots: BiteShots) throws -> [String] { try shots.shots.map { String(decoding: try Data(contentsOf: $0.file), as: UTF8.self) } }

    @Test func finishedShotsAreThereNextTime_inOrder_andOneCutOffHalfwayWaitsForAnAnswer() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        var shots = try await open()
        for i in 1...11 { try record(&shots, "\(i)", seconds: 1) }
        try Data("half".utf8).write(to: shots.inProgress)

        var again = try await open(unreadable: "recording.mov")
        #expect(try words(again) == (1...11).map(String.init))
        #expect(again.unreadable == [again.inProgress])
        #expect(again.hasLeftover)
        try again.deleteUnreadable()
        #expect(again.unreadable.isEmpty && !again.hasLeftover)
        #expect(try await open().shots.count == 11)
    }

    /// The phone was locked during a shot, and the app was closed before it could keep it.
    @Test func aFinishedShotThatWasNeverKeptIsKeptNextTime() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        var shots = try await open()
        try record(&shots, "1")
        try record(&shots, "2")
        try Data("locked".utf8).write(to: shots.inProgress)

        let again = try await open(unreadable: "2.mov")
        #expect(try words(again) == ["1", "locked"])
        #expect(!FileManager.default.fileExists(atPath: again.inProgress.path))
        #expect(try words(try await open()) == ["1", "2", "locked"])
    }

    /// Keeping it failed once. The next shot may not be recorded over it.
    @Test func whatIsLeftFromTheShotBeforeIsKeptFirst() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        var shots = try await open()
        try shots.clear(nil)
        #expect(shots.shots.isEmpty)
        try Data("left".utf8).write(to: shots.inProgress)
        try shots.clear(4)
        #expect(try words(shots) == ["left"])
        try Data("half".utf8).write(to: shots.inProgress)
        try shots.clear(nil)
        #expect(try words(shots) == ["left"])
        #expect(!FileManager.default.fileExists(atPath: shots.inProgress.path))
    }

    @Test func anotherAccountSeesNothing_andDeletesNothing() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        var mine = try await open()
        try record(&mine, "mine")
        var theirs = try await open("b")
        #expect(theirs.shots.isEmpty)
        try theirs.deleteAll()
        #expect(try await open().shots.count == 1)
    }

    @Test func theLastShotGoes_downToNone_andThenAllOfThem() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        var shots = try await open()
        try record(&shots, "1"); try record(&shots, "2")
        try shots.deleteLast()
        #expect(try words(shots) == ["1"])
        try shots.deleteLast()
        try shots.deleteLast()
        #expect(shots.shots.isEmpty)
        #expect(try await open().shots.isEmpty)
        try record(&shots, "3")
        try shots.deleteAll()
        #expect(shots.shots.isEmpty)
        #expect(try await open().shots.isEmpty)
        // And the next shot has a place.
        try record(&shots, "4")
        #expect(try words(try await open()) == ["4"])
    }

    @Test func aShotThatCantBeReadIsLeftOut_butNeitherDeletedNorWrittenOver() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        var shots = try await open()
        try record(&shots, "1"); try record(&shots, "2")
        var later = try await open(unreadable: "2.mov")
        #expect(try words(later) == ["1"])
        #expect(later.unreadable.map(\.lastPathComponent) == ["2.mov"])
        try record(&later, "3")
        let all = try await open()
        #expect(try words(all) == ["1", "2", "3"])
        #expect(all.unreadable.isEmpty)
    }

    @Test func atLeastOneSecond_atMostFifteen() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        var shots = try await open()
        #expect(!shots.isLongEnough && shots.left == 15)
        try record(&shots, "1", seconds: 0.9)
        #expect(!shots.isLongEnough)
        try record(&shots, "2", seconds: 6.6)
        #expect(shots.isLongEnough && !shots.isFull && shots.left == 7.5)
        #expect(shots.ends.map { ($0 * 100).rounded() } == [6, 50])
        try record(&shots, "3", seconds: 7.52)
        #expect(shots.isFull && shots.left == 0 && shots.ends.last == 1)
    }

    @Test func shotsStayOutOfBackups() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        var shots = try await open()
        let folder = BiteShots.folder(for: "a", in: root)
        #expect(try folder.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
        // Also when the folder went missing in the meantime.
        try FileManager.default.removeItem(at: folder)
        try shots.clear(nil)
        #expect(try BiteShots.folder(for: "a", in: root).resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
    }
}
