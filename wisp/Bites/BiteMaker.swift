import AVFoundation
import Observation

/// Makes a Bite: the shots, then the finished clip. The screens only show what this says.
///
/// Every shot is saved as it ends, so leaving at any point loses nothing.
@Observable
@MainActor
final class BiteMaker {
    enum Screen: Equatable { case opening, unread, camera, preview }
    enum Clip: Equatable { case making, ready(URL), failed }

    typealias Join = @Sendable ([URL], URL) async throws -> Void

    private(set) var screen = Screen.opening
    private(set) var clip = Clip.making
    /// Making the clip is taking a while.
    private(set) var isSlow = false
    private(set) var isPhoneFull = false
    /// The first of two taps on "Delete last shot".
    private(set) var isDeleting = false
    private(set) var camera: BiteCamera?
    /// Saved shots were found that can't be read. The others are in here as well.
    private var found: BiteShots?

    @ObservationIgnored private let folder: URL
    @ObservationIgnored private let join: Join
    @ObservationIgnored private let length: (URL) async -> Double?
    @ObservationIgnored private let room: () -> Int64?
    @ObservationIgnored private let slowAfter: Duration
    @ObservationIgnored private let asksFor: Duration
    @ObservationIgnored private var work: Task<Void, Never>?
    @ObservationIgnored private var question: Task<Void, Never>?
    @ObservationIgnored private var isClosed = false

    /// 15 seconds of shots and the finished clip come to about 30 MB. The phone needs some as well.
    static let roomNeeded: Int64 = 100_000_000

    init(
        folder: URL,
        slowAfter: Duration = .seconds(5),
        asksFor: Duration = .seconds(4),
        length: @escaping (URL) async -> Double? = { await BiteMaker.length(of: $0) },
        room: @escaping () -> Int64? = { BiteMaker.room() },
        join: @escaping Join = { try await BiteJoin.join($0, to: $1) }
    ) {
        self.folder = folder
        self.slowAfter = slowAfter
        self.asksFor = asksFor
        self.length = length
        self.room = room
        self.join = join
    }

    var shots: [BiteShots.Shot] { camera?.shots.shots ?? [] }
    var canGoOn: Bool { camera.map { !$0.isRecording && $0.shots.isLongEnough } ?? false }
    var canRecord: Bool { !isPhoneFull && camera?.canRecord == true }
    /// False when the whole folder can't be read: then there's nothing to choose from.
    var canDiscardUnread: Bool { found != nil }
    var button: BitePress.Button { BitePress.Button(canRecord: canRecord, isRecording: camera?.isRecording == true, isSaving: camera?.isSaving == true) }

    /// Finds the shots of last time. The camera itself is turned on by the camera screen.
    func open() async {
        guard camera == nil else { return }
        screen = .opening
        found = nil
        do {
            let shots = try await BiteShots(folder: folder, length: length)
            guard !isClosed, camera == nil else { return }
            if shots.unreadable.isEmpty { use(shots) } else {
                found = shots
                screen = .unread
            }
        } catch {
            if !isClosed { screen = .unread }
        }
    }

    /// Only the ones that can't be read go. False when the phone wouldn't delete them.
    func discardUnread() -> Bool {
        guard var shots = found, camera == nil else { return true }
        do { try shots.deleteUnreadable() } catch {
            found = shots
            return false
        }
        use(shots)
        return true
    }

    private func use(_ shots: BiteShots) {
        found = nil
        camera = BiteCamera(shots: shots)
        screen = .camera
    }

    // MARK: - Recording

    /// Before the camera asks for anything, so that a full phone is known before the first shot.
    func lookForRoom() {
        guard let camera, !camera.isRecording else { return }
        isPhoneFull = room().map { $0 < Self.roomNeeded } ?? false
    }

    func startShot() {
        keepLastShot()
        lookForRoom()
        if canRecord { camera?.startShot() }
    }

    func endShot() async { await camera?.endShot() }

    /// Asks first. The second tap deletes it, and a while later it's a first tap again.
    func deleteLastShot() {
        question?.cancel()
        if isDeleting {
            isDeleting = false
            try? camera?.deleteLastShot()
            lookForRoom()
        } else {
            isDeleting = true
            question = Task { [weak self, asksFor] in
                try? await Task.sleep(for: asksFor)
                if !Task.isCancelled { self?.isDeleting = false }
            }
        }
    }

    private func keepLastShot() {
        question?.cancel()
        isDeleting = false
    }

    // MARK: - The finished clip

    func preview() {
        guard canGoOn, screen == .camera else { return }
        keepLastShot()
        screen = .preview
        make()
    }

    /// Also for another try, after it failed.
    func make() {
        guard let shots = camera?.shots else { return }
        let before = work
        before?.cancel()
        clip = .making
        isSlow = false
        work = Task { [weak self, join, slowAfter] in
            // The one before may still be writing the same file.
            await before?.value
            let clock = Task { [weak self] in
                try? await Task.sleep(for: slowAfter)
                if !Task.isCancelled { self?.isSlow = true }
            }
            defer { clock.cancel() }
            guard !Task.isCancelled else { return }
            do {
                try await join(shots.shots.map(\.file), shots.finished)
                if !Task.isCancelled { self?.clip = .ready(shots.finished) }
            } catch {
                if !Task.isCancelled { self?.clip = .failed }
            }
        }
    }

    /// Every shot is still there.
    func back() {
        guard screen == .preview else { return }
        work?.cancel()
        clip = .making
        screen = .camera
    }

    // MARK: - Leaving

    /// Turns the camera and the microphone off. The shots stay. False when it was closed before.
    @discardableResult
    func close() async -> Bool {
        guard !isClosed else { return false }
        isClosed = true
        question?.cancel()
        work?.cancel()
        await camera?.stop()
        await camera?.clearLeftover(length)
        return true
    }

    /// False when the phone wouldn't delete them.
    func discard() async -> Bool {
        await camera?.endShot()
        work?.cancel()
        // It may be writing a file in the same folder.
        await work?.value
        do { try camera?.deleteAllShots() } catch { return false }
        return true
    }

    // MARK: - What the phone says

    /// Nil when it can't be played, or isn't there.
    nonisolated static func length(of file: URL) async -> Double? {
        guard let track = try? await AVURLAsset(url: file).loadTracks(withMediaType: .video).first else { return nil }
        return try? await track.load(.timeRange).duration.seconds
    }

    /// Bytes, or nil when the phone doesn't say.
    nonisolated static func room() -> Int64? {
        let home = URL(fileURLWithPath: NSHomeDirectory())
        return try? home.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage
    }
}

/// The record button: hold to record and let go to end the shot, or tap to record hands-free
/// and tap again to end it.
struct BitePress {
    enum Act { case start, end }
    enum Button: Equatable {
        case ready, recording
        /// Such as while the last shot is being saved.
        case waiting

        init(canRecord: Bool, isRecording: Bool, isSaving: Bool) {
            self = isRecording && !isSaving ? .recording : canRecord ? .ready : .waiting
        }
    }

    /// Let go sooner than this, it was a tap.
    static let tap = 0.3
    /// The finger is down since then, unless it only ended a shot.
    private var since: Date?
    private var started = false
    private var isDown = false

    /// Also told each time the finger moves. Only the first time counts.
    mutating func down(at now: Date, _ button: Button) -> Act? {
        guard !isDown else { return nil }
        isDown = true
        if button == .recording { return .end }
        since = now
        started = button == .ready
        return started ? .start : nil
    }

    /// The button can be used again. A finger that was waiting for that starts the shot.
    mutating func ready() -> Act? {
        guard since != nil, !started else { return nil }
        started = true
        return .start
    }

    mutating func up(at now: Date) -> Act? {
        isDown = false
        guard let since else { return nil }
        self.since = nil
        return !started || now.timeIntervalSince(since) < Self.tap ? nil : .end
    }

    /// The system took the touch away, for a call or a swipe from the edge.
    mutating func lost() -> Act? {
        isDown = false
        guard since != nil else { return nil }
        since = nil
        return started ? .end : nil
    }
}
