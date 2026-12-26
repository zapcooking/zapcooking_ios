import AVFoundation
import Observation

/// Makes a Bite: the shots or a chosen video, then the finished clip with its caption and recipe.
/// The screens only show what this says.
///
/// Every shot and change is saved at once, so leaving at any point loses nothing.
@Observable
@MainActor
final class BiteMaker {
    enum Screen: Equatable { case opening, unread, camera, preview }
    enum Clip: Equatable { case making, ready(URL), failed }

    typealias Join = @Sendable ([URL], URL) async throws -> Void

    /// Sent last time, and a relay turned out to have it.
    struct Live {
        let event: NostrEvent
        let everywhere: Bool
    }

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
    private(set) var draft = BiteDraft()
    /// A chosen video is being looked at.
    private(set) var isChecking = false
    /// Why the video that was chosen last can't be used.
    private(set) var problem: BiteUpload.Problem?
    /// The phone wouldn't store the last change. It's still here until this is closed.
    private(set) var isUnsaved = false
    private(set) var isPosted = false
    private(set) var live: Live?

    @ObservationIgnored private let owner: String
    @ObservationIgnored private let folder: URL
    /// Whether a video can be used, and what kind it is.
    @ObservationIgnored private let check: (URL) async throws -> String
    /// How many of the relays we publish to have the event.
    @ObservationIgnored private let find: (NostrEvent) async -> Int
    @ObservationIgnored private let join: Join
    @ObservationIgnored private let length: (URL) async -> Double?
    @ObservationIgnored private let room: () -> Int64?
    @ObservationIgnored private let slowAfter: Duration
    @ObservationIgnored private let asksFor: Duration
    @ObservationIgnored private var work: Task<Void, Never>?
    @ObservationIgnored private var question: Task<Void, Never>?
    @ObservationIgnored private var looking: Task<Void, Never>?
    @ObservationIgnored private var isClosed = false

    /// 15 seconds of shots and the finished clip come to about 30 MB. The phone needs some as well.
    static let roomNeeded: Int64 = 100_000_000

    init(
        owner: String,
        folder: URL,
        slowAfter: Duration = .seconds(5),
        asksFor: Duration = .seconds(4),
        length: @escaping (URL) async -> Double? = { await BiteMaker.length(of: $0) },
        room: @escaping () -> Int64? = { BiteMaker.room() },
        check: @escaping (URL) async throws -> String = { try await BiteUpload.prepare($0).mime },
        find: @escaping (NostrEvent) async -> Int = { await BitePost.count(of: $0.id, PoolBiteRelays(retry: true).ask) },
        join: @escaping Join = { try await BiteJoin.join($0, to: $1) }
    ) {
        self.owner = owner
        self.folder = folder
        self.check = check
        self.find = find
        self.slowAfter = slowAfter
        self.asksFor = asksFor
        self.length = length
        self.room = room
        self.join = join
    }

    var shots: [BiteShots.Shot] { camera?.shots.shots ?? [] }
    /// Without shots, a chosen or uploaded video will do.
    var canGoOn: Bool {
        guard let camera, !camera.isRecording, !isChecking else { return false }
        return camera.shots.shots.isEmpty ? kept != nil : camera.shots.isLongEnough
    }
    var canRecord: Bool { !isPhoneFull && !isChecking && camera?.canRecord == true }
    /// Shots are put away first, one by one, so that none is lost by accident.
    var canChoose: Bool { camera?.isRecording == false && !isChecking && shots.isEmpty }
    /// Worth asking about before it's closed.
    var hasSomething: Bool { !shots.isEmpty || kept != nil || !draft.isBlank }
    /// The video when there are no shots: chosen, or already uploaded.
    private var kept: URL? { BiteShots.chosen(in: folder) ?? draft.video.flatMap { URL(string: $0.url) } }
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
        do {
            // What was uploaded had the discarded ones in it. That goes first, or it could still be posted.
            if !shots.shots.isEmpty, var draft = BiteDraft.load(from: folder), draft.video != nil {
                draft.video = nil
                try draft.save(in: folder)
            }
            try shots.deleteUnreadable()
        } catch {
            found = shots
            return false
        }
        use(shots)
        return true
    }

    private func use(_ shots: BiteShots) {
        found = nil
        camera = BiteCamera(shots: shots)
        draft = BiteDraft.load(from: folder) ?? BiteDraft()
        // Ready to post: with a video that's only on this phone after its upload failed, or one
        // that's uploaded already.
        if shots.shots.isEmpty ? kept != nil : draft.video != nil { showClip() } else { screen = .camera }
        lookForLive()
    }

    /// It may have been sent last time, with the answer lost or the app closed. If it was changed
    /// since, the change still has to be posted over it.
    private func lookForLive() {
        guard let signed = draft.signed, BiteTemplate.isUpToDate(draft, by: owner) else { return }
        looking = Task { [weak self, find] in
            let count = await find(signed)
            guard count > 0, !Task.isCancelled, let self, !isPosted, !isClosed,
                  draft.signed?.id == signed.id, BiteTemplate.isUpToDate(draft, by: owner) else { return }
            try? camera?.deleteAllShots()
            live = Live(event: signed, everywhere: count == BiteDeletion.confirm.count)
        }
    }

    // MARK: - What goes with it

    func setCaption(_ text: String) {
        draft.caption = String(text.prefix(BiteDraft.longestCaption))
        save()
    }

    func setRecipe(_ recipe: BiteDraft.Recipe?) {
        draft.recipe = recipe
        save()
    }

    /// Nothing is written once it's posted: from there it's `BitePosting`'s.
    private func save() {
        guard !isPosted, !isClosed, live == nil else { return }
        if draft.isBlank {
            BiteDraft.delete(from: folder)
            isUnsaved = false
        } else {
            isUnsaved = (try? draft.save(in: folder)) == nil
        }
    }

    /// Before the clip changes: what was uploaded is out of date then. False when the phone
    /// wouldn't store that. The clip must stay as it is, or Post would send the old one later.
    private func dropUpload() -> Bool {
        guard let video = draft.video else { return true }
        draft.video = nil
        save()
        if BiteDraft.load(from: folder)?.video == nil { return true }
        draft.video = video
        isUnsaved = false
        isPhoneFull = true
        return false
    }

    // MARK: - Choosing a video

    /// `load` gives a copy that may be deleted, or nil when nothing was chosen.
    func choose(_ load: () async throws -> URL?) async {
        guard canChoose else { return }
        problem = nil
        isChecking = true
        defer { isChecking = false }
        do {
            guard let copy = try await load() else { return }
            defer { try? FileManager.default.removeItem(at: copy) }
            let mime = try await check(copy)
            let uploaded = draft.video
            guard !isClosed, dropUpload() else { return }
            do { try BiteShots.setChosen(copy, isQuickTime: mime == "video/quicktime", in: folder) } catch {
                draft.video = uploaded
                save()
                throw error
            }
        } catch {
            // What was there before still is.
            problem = error as? BiteUpload.Problem ?? .unopened
            return
        }
        showClip()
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
        problem = nil
        guard canRecord, dropUpload() else { return }
        camera?.startShot()
    }

    func endShot() async { await camera?.endShot() }

    /// Asks first. The second tap deletes it, and a while later it's a first tap again.
    func deleteLastShot() {
        question?.cancel()
        if isDeleting {
            isDeleting = false
            guard dropUpload() else { return }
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
        problem = nil
        showClip()
    }

    private func showClip() {
        screen = .preview
        if shots.isEmpty, let kept {
            work?.cancel()
            clip = .ready(kept)
        } else {
            // The shots took its place.
            BiteShots.deleteChosen(in: folder)
            make()
        }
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

    /// `start`: whether it's being posted now. Another tap does nothing.
    func post(_ start: (BiteDraft, _ file: URL?) -> Bool) -> Bool {
        guard screen == .preview, !isPosted, live == nil, case .ready(let video) = clip else { return false }
        isPosted = start(draft, video.isFileURL ? video : nil)
        if isPosted { looking?.cancel() }
        return isPosted
    }

    // MARK: - Leaving

    /// Turns the camera and the microphone off. The shots stay. False when it was closed before.
    @discardableResult
    func close() async -> Bool {
        guard !isClosed else { return false }
        isClosed = true
        question?.cancel()
        looking?.cancel()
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
        draft = BiteDraft()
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
