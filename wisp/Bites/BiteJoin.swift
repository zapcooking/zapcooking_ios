import AVFoundation
import Synchronization

/// Puts the shots of a Bite together in the one file that is posted: an ordinary MP4 with H.264
/// picture and AAC sound, 720 by 1280, upright, in ordinary colour. Nothing of a shot but its
/// picture and sound is taken over, so its location isn't either.
nonisolated enum BiteJoin {
    enum Failure: Error { case noPicture, notWritten }

    static let size = CGSize(width: 720, height: 1280)
    /// 15 seconds come to about 8 MB. The most allowed is 10.
    private static let pictureBits = 4_000_000
    private static let soundBits = 128_000
    private static let rate: CMTimeScale = 30

    /// The shots stay as they are. If it fails or is cancelled, there's no file.
    static func join(_ shots: [URL], to file: URL, longest: Double = BiteShots.longest) async throws {
        try? FileManager.default.removeItem(at: file)
        do {
            try await make(shots, file, longest)
        } catch {
            try? FileManager.default.removeItem(at: file)
            try Task.checkCancellation()
            throw error
        }
    }

    private static func make(_ shots: [URL], _ file: URL, _ longest: Double) async throws {
        let whole = AVMutableComposition()
        guard let picture = whole.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else { throw Failure.noPicture }
        var sound: AVMutableCompositionTrack?
        let layer = AVMutableVideoCompositionLayerInstruction(assetTrack: picture)
        let limit = CMTime(seconds: longest, preferredTimescale: 600)
        var end = CMTime.zero

        for shot in shots {
            let asset = AVURLAsset(url: shot, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
            guard let from = try await asset.loadTracks(withMediaType: .video).first else { throw Failure.noPicture }
            let (all, natural, turn) = try await from.load(.timeRange, .naturalSize, .preferredTransform)
            let taken = CMTimeRange(start: all.start, duration: min(all.duration, limit - end))
            guard taken.duration > .zero else { break }
            try picture.insertTimeRange(taken, of: from, at: end)
            layer.setTransform(fill(natural, turn), at: end)
            // Without the microphone a shot has no sound. The others keep theirs, in step.
            if let voice = try await asset.loadTracks(withMediaType: .audio).first {
                let heard = try await voice.load(.timeRange).intersection(taken)
                if heard.duration > .zero {
                    if sound == nil { sound = whole.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) }
                    try sound?.insertTimeRange(heard, of: voice, at: end + (heard.start - taken.start))
                }
            }
            end = end + taken.duration
        }
        guard end > .zero else { throw Failure.noPicture }

        let instruction = AVMutableVideoCompositionInstruction()
        instruction.timeRange = CMTimeRange(start: .zero, duration: end)
        instruction.layerInstructions = [layer]
        let look = AVMutableVideoComposition()
        look.renderSize = size
        look.frameDuration = CMTime(value: 1, timescale: rate)
        look.instructions = [instruction]
        look.colorPrimaries = AVVideoColorPrimaries_ITU_R_709_2
        look.colorTransferFunction = AVVideoTransferFunction_ITU_R_709_2
        look.colorYCbCrMatrix = AVVideoYCbCrMatrix_ITU_R_709_2

        try await write(whole, picture, sound, look, until: end, to: file)
    }

    /// Turns a shot upright and lets it fill the picture, cut off evenly where it's too wide or too high.
    static func fill(_ natural: CGSize, _ turn: CGAffineTransform) -> CGAffineTransform {
        let upright = CGRect(origin: .zero, size: natural).applying(turn)
        let scale = max(size.width / upright.width, size.height / upright.height)
        return turn
            .concatenating(CGAffineTransform(translationX: -upright.midX, y: -upright.midY))
            .concatenating(CGAffineTransform(scaleX: scale, y: scale))
            .concatenating(CGAffineTransform(translationX: size.width / 2, y: size.height / 2))
    }

    private static func write(_ whole: AVComposition, _ picture: AVCompositionTrack, _ sound: AVCompositionTrack?,
                              _ look: AVVideoComposition, until end: CMTime, to file: URL) async throws {
        let reader = try AVAssetReader(asset: whole)
        reader.timeRange = CMTimeRange(start: .zero, duration: end)
        let writer = try AVAssetWriter(outputURL: file, fileType: .mp4)
        writer.shouldOptimizeForNetworkUse = true
        var lanes: [Lane] = []

        let frames = AVAssetReaderVideoCompositionOutput(videoTracks: [picture], videoSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
        ])
        frames.videoComposition = look
        lanes.append(Lane(output: frames, input: AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: size.width,
            AVVideoHeightKey: size.height,
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
            ],
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: pictureBits,
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
                AVVideoMaxKeyFrameIntervalDurationKey: 1,
            ],
        ])))
        if let sound {
            lanes.append(Lane(output: AVAssetReaderAudioMixOutput(audioTracks: [sound], audioSettings: nil), input: AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 44_100,
                AVNumberOfChannelsKey: 1,
                AVEncoderBitRateKey: soundBits,
            ])))
        }
        for lane in lanes {
            lane.input.expectsMediaDataInRealTime = false
            guard reader.canAdd(lane.output), writer.canAdd(lane.input) else { throw Failure.notWritten }
            reader.add(lane.output)
            writer.add(lane.input)
        }
        guard reader.startReading() else { throw reader.error ?? Failure.notWritten }
        guard writer.startWriting() else { throw writer.error ?? Failure.notWritten }
        writer.startSession(atSourceTime: .zero)

        await withTaskCancellationHandler {
            await withTaskGroup(of: Void.self) { group in
                for lane in lanes {
                    group.addTask {
                        // When one can't go on, the other may wait for a call that never comes.
                        if await !lane.run() { lanes.forEach { $0.stop() } }
                    }
                }
            }
        } onCancel: {
            lanes.forEach { $0.stop() }
        }
        // Only now: the reader may not be stopped while a lane takes a sample from it.
        let isWhole = lanes.allSatisfy(\.isWhole)
        if reader.status == .reading { reader.cancelReading() }
        if Task.isCancelled || !isWhole || writer.status != .writing || reader.status != .completed {
            // Read before it's cancelled. It says when the phone is full.
            let why = writer.error ?? reader.error ?? Failure.notWritten
            if writer.status == .writing { writer.cancelWriting() }
            throw why
        }
        writer.endSession(atSourceTime: end)
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? Failure.notWritten }
    }

    /// Picture or sound, on its way from the reader to the writer. All but the flag belongs to `queue`.
    private final class Lane: @unchecked Sendable {
        let output: AVAssetReaderOutput
        let input: AVAssetWriterInput
        private let queue = DispatchQueue(label: "bite-join")
        private let isStopped = Atomic(false)
        private var done: CheckedContinuation<Bool, Never>?
        private var reachedEnd = false

        init(output: AVAssetReaderOutput, input: AVAssetWriterInput) {
            self.output = output
            self.input = input
        }

        /// Every sample was read and written.
        var isWhole: Bool { queue.sync { reachedEnd } }

        /// Returns when it's over, and whether every sample came across.
        func run() async -> Bool {
            await withCheckedContinuation { done in
                queue.async { [self] in
                    self.done = done
                    if isStopped.load(ordering: .relaxed) { return end() }
                    input.requestMediaDataWhenReady(on: queue) { [self] in
                        while self.done != nil, input.isReadyForMoreMediaData {
                            if isStopped.load(ordering: .relaxed) { return end() }
                            guard let sample = output.copyNextSampleBuffer() else {
                                reachedEnd = true
                                return end()
                            }
                            if !input.append(sample) { return end() }
                        }
                    }
                }
            }
        }

        /// After the sample it's working on.
        func stop() {
            isStopped.store(true, ordering: .relaxed)
            queue.async { [self] in end() }
        }

        private func end() {
            guard let done else { return }
            self.done = nil
            input.markAsFinished()
            done.resume(returning: reachedEnd)
        }
    }
}
