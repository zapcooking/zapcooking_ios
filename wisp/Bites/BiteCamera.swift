import AVFoundation
import Observation
import UIKit

/// The camera behind a Bite: records shots, flips between them, and keeps each one in `BiteShots`
/// as soon as it ends, whatever ended it: a tap, the time limit, a call, or the lock button.
@Observable
@MainActor
final class BiteCamera {
    enum State: Equatable {
        case off, starting, ready
        /// Not allowed in Settings.
        case refused
        /// Another app has it, or a call does.
        case taken
        /// No camera that works here, such as in the simulator.
        case missing
    }

    private(set) var state = State.off
    /// Without the microphone, shots have no sound.
    private(set) var hasSound = false
    private(set) var isBack = true
    /// Until the shot is saved, which takes a moment after it was told to end.
    private(set) var isRecording = false
    /// The shot was told to end and isn't saved yet.
    private(set) var isSaving = false
    /// Since the shot began.
    private(set) var recorded = 0.0
    private(set) var shots: BiteShots
    /// The last shot saved nothing. Cleared when the next one starts.
    private(set) var lostShot = false

    var canRecord: Bool { state == .ready && !isRecording && !isEnding && !shots.isFull }
    var canFlip: Bool { state == .ready && !isRecording && !isEnding }

    /// Goes on screen as it is. It mirrors the front camera, the film doesn't.
    let preview: AVCaptureVideoPreviewLayer

    private var session: AVCaptureSession { rig.session }
    private let rig = BiteCameraRig()
    /// Says how far the camera in use is turned: not every phone's is mounted the same way.
    private var level: AVCaptureDevice.RotationCoordinator?
    private var levelWatch: NSKeyValueObservation?
    private var isEnding = false
    /// Closed, or a new start: answers to an older one don't count.
    private var turn = 0
    private var clock: Task<Void, Never>?
    private var watchers: [any NSObjectProtocol] = []

    init(shots: BiteShots) {
        self.shots = shots
        preview = AVCaptureVideoPreviewLayer(session: rig.session)
        preview.videoGravity = .resizeAspectFill
    }

    /// Asks for the camera and the microphone the first time, and turns them on.
    func start() async {
        guard state != .starting, state != .ready else { return }
        turn += 1
        let mine = turn
        state = .starting
        guard await AVCaptureDevice.requestAccess(for: .video) else { return settle(.refused, mine) }
        let sound = await AVCaptureDevice.requestAccess(for: .audio)
        guard mine == turn else { return }
        watch()
        let works = await rig.start(back: isBack, sound: sound)
        guard mine == turn else {
            if state == .off { await rig.stop() }
            return
        }
        hasSound = works && rig.hasSound
        setLevel()
        settle(!works ? .missing : session.isInterrupted ? .taken : .ready, mine)
    }

    private func settle(_ new: State, _ mine: Int) { if mine == turn { state = new } }

    /// Off at once, the microphone too. A shot in progress ends first and is kept.
    func stop() async {
        turn += 1
        state = .off
        watchers.forEach(NotificationCenter.default.removeObserver)
        watchers = []
        await endShot()
        if state == .off { await rig.stop() }
    }

    func flip() async {
        guard canFlip else { return }
        isEnding = true
        defer { isEnding = false }
        if await rig.use(back: !isBack) { isBack.toggle() }
        setLevel()
    }

    private func setLevel() {
        levelWatch = nil
        level = rig.device.map { AVCaptureDevice.RotationCoordinator(device: $0, previewLayer: preview) }
        turnPreview()
        // The angle is only right once the preview is on screen.
        levelWatch = level?.observe(\.videoRotationAngleForHorizonLevelPreview) { [weak self] _, _ in
            Task { @MainActor [weak self] in self?.turnPreview() }
        }
    }

    private func turnPreview() {
        guard let angle = level?.videoRotationAngleForHorizonLevelPreview, let connection = preview.connection,
              connection.isVideoRotationAngleSupported(angle) else { return }
        connection.videoRotationAngle = angle
    }

    func startShot() {
        guard canRecord else { return }
        isRecording = true
        lostShot = false
        recorded = 0
        // The phone goes on for a moment when the app leaves the screen, so that the shot can be finished.
        let time = UIApplication.shared.beginBackgroundTask(withName: "Bite shot")
        let file = shots.inProgress
        let left = shots.left
        shot += 1
        let mine = shot
        clock = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(50))
                guard let self, !Task.isCancelled else { return }
                recorded = min(left, rig.recorded)
            }
        }
        work = Task {
            // One that couldn't be kept before gets another try, and is never recorded over.
            let old = await BiteCameraRig.length(file)
            var seconds: Double?
            if (try? shots.clear(old)) != nil {
                seconds = await rig.record(mine, to: file, longest: old == nil ? left : shots.left, angle: level?.videoRotationAngleForHorizonLevelPreview ?? 90)
            }
            clock?.cancel()
            isRecording = false
            isSaving = false
            recorded = 0
            do {
                guard let seconds, seconds > 0 else { throw CocoaError(.fileReadCorruptFile) }
                try shots.keep(seconds: seconds)
            } catch {
                lostShot = true
            }
            UIApplication.shared.endBackgroundTask(time)
        }
    }
    private var work: Task<Void, Never>?
    private var shot = 0

    /// Returns once the shot is kept.
    func endShot() async {
        guard isRecording else { return }
        isSaving = true
        rig.end(shot)
        await work?.value
    }

    func deleteLastShot() throws {
        guard !isRecording else { return }
        try shots.deleteLast()
    }

    func deleteAllShots() throws {
        guard !isRecording else { return }
        try shots.deleteAll()
    }

    /// On leaving, for a shot that couldn't be kept: another try, as before the next shot. Otherwise
    /// it would be there next time as a Bite that can't be opened.
    func clearLeftover(_ length: (URL) async -> Double?) async {
        guard !isRecording, shots.hasLeftover else { return }
        let seconds = await length(shots.inProgress)
        // The account and its folder may be gone by now.
        if !isRecording, shots.hasLeftover { try? shots.clear(seconds) }
    }

    /// Calls, other apps, and the camera's own faults.
    private func watch() {
        guard watchers.isEmpty else { return }
        func on(_ name: Notification.Name, _ object: Any?, _ act: @escaping @MainActor (BiteCamera) async -> Void) {
            watchers.append(NotificationCenter.default.addObserver(forName: name, object: object, queue: .main) { [weak self] _ in
                Task { @MainActor in if let self { await act(self) } }
            })
        }
        on(AVCaptureSession.wasInterruptedNotification, session) { me in
            if me.state == .ready { me.state = .taken }
            await me.endShot()
        }
        on(AVCaptureSession.interruptionEndedNotification, session) { me in
            if me.state == .taken { me.state = .ready }
        }
        on(AVCaptureSession.runtimeErrorNotification, session) { me in
            await me.endShot()
            guard me.state == .ready || me.state == .taken else { return }
            me.state = .off
            await me.start()
        }
        on(UIApplication.willResignActiveNotification, nil) { me in await me.endShot() }
    }
}

/// What has to happen off the main thread. Everything here runs on `queue`.
private nonisolated final class BiteCameraRig: NSObject, AVCaptureFileOutputRecordingDelegate, @unchecked Sendable {
    let session = AVCaptureSession()
    private let queue = DispatchQueue(label: "bite-camera")
    private let output = AVCaptureMovieFileOutput()
    private var picture: AVCaptureDeviceInput?
    private var ended: CheckedContinuation<Double?, Never>?
    private var current = 0
    /// The newest shot that was told to end, perhaps before the camera had begun to write it.
    private var last = 0

    var hasSound: Bool { queue.sync { session.inputs.contains { ($0 as? AVCaptureDeviceInput)?.device.hasMediaType(.audio) == true } } }
    var device: AVCaptureDevice? { queue.sync { picture?.device } }
    var recorded: Double {
        let seconds = output.recordedDuration.seconds
        return seconds.isFinite ? seconds : 0
    }

    /// Nil when it can't be played, or isn't there.
    static func length(_ file: URL) async -> Double? {
        guard let track = try? await AVURLAsset(url: file).loadTracks(withMediaType: .video).first else { return nil }
        return try? await track.load(.timeRange).duration.seconds
    }

    private func onQueue<T: Sendable>(_ act: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { done in queue.async { done.resume(returning: act()) } }
    }

    func start(back: Bool, sound: Bool) async -> Bool {
        await onQueue { [self] in
            session.beginConfiguration()
            session.sessionPreset = session.canSetSessionPreset(.hd1280x720) ? .hd1280x720 : .high
            let seen = setPicture(back: back)
            if sound, !session.inputs.contains(where: { ($0 as? AVCaptureDeviceInput)?.device.hasMediaType(.audio) == true }),
               let microphone = AVCaptureDevice.default(for: .audio), let input = try? AVCaptureDeviceInput(device: microphone), session.canAddInput(input) {
                session.addInput(input)
            }
            if !session.outputs.contains(output), session.canAddOutput(output) { session.addOutput(output) }
            setConnection()
            session.commitConfiguration()
            guard seen, session.outputs.contains(output) else { return false }
            if !session.isRunning { session.startRunning() }
            return session.isRunning || session.isInterrupted
        }
    }

    func stop() async { await onQueue { [self] in if session.isRunning { session.stopRunning() } } }

    func use(back: Bool) async -> Bool {
        await onQueue { [self] in
            session.beginConfiguration()
            defer { session.commitConfiguration() }
            let changed = setPicture(back: back)
            setConnection()
            return changed
        }
    }

    /// The other camera takes over, or the one in use stays.
    private func setPicture(back: Bool) -> Bool {
        let place: AVCaptureDevice.Position = back ? .back : .front
        if picture?.device.position == place { return true }
        guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: place),
              let input = try? AVCaptureDeviceInput(device: device) else { return false }
        let old = picture
        if let old { session.removeInput(old) }
        guard session.canAddInput(input) else {
            if let old { session.addInput(old) }
            return false
        }
        session.addInput(input)
        picture = input
        return true
    }

    /// Every flip makes a new connection, so this is set again each time.
    private func setConnection() {
        guard let connection = output.connection(with: .video) else { return }
        if connection.isVideoMirroringSupported {
            // Only the preview of the front camera is mirrored.
            connection.automaticallyAdjustsVideoMirroring = false
            connection.isVideoMirrored = false
        }
        if connection.isVideoStabilizationSupported { connection.preferredVideoStabilizationMode = .auto }
        if output.availableVideoCodecTypes.contains(.h264) { output.setOutputSettings([AVVideoCodecKey: AVVideoCodecType.h264], for: connection) }
    }

    /// Returns when the shot is over: how long it is, or nil when nothing was saved.
    func record(_ shot: Int, to file: URL, longest: Double, angle: CGFloat) async -> Double? {
        await withCheckedContinuation { done in
            queue.async { [self] in
                guard session.isRunning, !session.isInterrupted, !output.isRecording, ended == nil, last < shot, longest > 0,
                      let connection = output.connection(with: .video), connection.isActive else {
                    return done.resume(returning: nil)
                }
                ended = done
                current = shot
                // As on screen, which is upright only.
                if connection.isVideoRotationAngleSupported(angle) { connection.videoRotationAngle = angle }
                output.maxRecordedDuration = CMTime(seconds: longest, preferredTimescale: 600)
                output.startRecording(to: file, recordingDelegate: self)
            }
        }
    }

    func end(_ shot: Int) {
        queue.async { [self] in
            last = max(last, shot)
            if shot == current, output.isRecording { output.stopRecording() }
        }
    }

    func fileOutput(_: AVCaptureFileOutput, didStartRecordingTo _: URL, from _: [AVCaptureConnection]) {
        queue.async { [self] in if last >= current { output.stopRecording() } }
    }

    func fileOutput(_: AVCaptureFileOutput, didFinishRecordingTo file: URL, from _: [AVCaptureConnection], error: (any Error)?) {
        Task {
            // The time limit and a call count as errors too, though the film is fine. Reading it tells.
            let seconds = await Self.length(file)
            queue.async { [self] in
                ended?.resume(returning: seconds)
                ended = nil
            }
        }
    }
}
