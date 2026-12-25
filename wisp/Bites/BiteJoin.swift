import AVFoundation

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

    static func join(_ shots: [URL], to file: URL, longest: Double = BiteShots.longest) async throws {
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

        try? FileManager.default.removeItem(at: file)
        do {
            try await write(whole, picture, sound, look, until: end, to: file)
        } catch {
            try? FileManager.default.removeItem(at: file)
            throw error
        }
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
                for lane in lanes { group.addTask { await lane.run() } }
            }
        } onCancel: {
            // Every lane then runs out, and ends.
            reader.cancelReading()
        }
        if Task.isCancelled || reader.status != .completed {
            writer.cancelWriting()
            try Task.checkCancellation()
            throw reader.error ?? Failure.notWritten
        }
        writer.endSession(atSourceTime: end)
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? Failure.notWritten }
    }

    /// Picture or sound, on its way from the reader to the writer.
    private struct Lane: @unchecked Sendable {
        let output: AVAssetReaderOutput
        let input: AVAssetWriterInput

        func run() async {
            let queue = DispatchQueue(label: "bite-join")
            await withCheckedContinuation { done in
                var isDone = false
                input.requestMediaDataWhenReady(on: queue) {
                    while !isDone, input.isReadyForMoreMediaData {
                        if let sample = output.copyNextSampleBuffer(), input.append(sample) { continue }
                        isDone = true
                        input.markAsFinished()
                        done.resume()
                    }
                }
            }
        }
    }
}
