import AVFoundation
import Testing
@testable import wisp

/// With made-up shots, in one colour each. Real cameras are for the test on real phones.
@Suite(.serialized)
struct BiteJoinTests {
    private let folder = URL.temporaryDirectory

    private enum Colour: UInt8 { case dark = 40, middle = 120, light = 210 }

    /// Written the way a camera does it: lying down, with a note that says to turn it.
    private func shot(_ colour: Colour, seconds: Double, size: CGSize = CGSize(width: 1280, height: 720), turned: Bool = true,
                      sound: Bool = true, location: Bool = false) async throws -> URL {
        let file = folder.appendingPathComponent("shot-\(UUID().uuidString).mov")
        let writer = try AVAssetWriter(outputURL: file, fileType: .mov)
        if location {
            let place = AVMutableMetadataItem()
            place.identifier = .quickTimeMetadataLocationISO6709
            place.value = "+48.8584+002.2945/" as NSString
            writer.metadata = [place]
        }
        let picture = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: size.width, AVVideoHeightKey: size.height,
        ])
        if turned { picture.transform = CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: size.height, ty: 0) }
        let frames = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: picture, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: size.width, kCVPixelBufferHeightKey as String: size.height,
        ])
        writer.add(picture)
        let voice = AVAssetWriterInput(mediaType: .audio, outputSettings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 44_100, AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 64_000,
        ])
        if sound { writer.add(voice) }
        #expect(writer.startWriting())
        writer.startSession(atSourceTime: .zero)

        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, Int(size.width), Int(size.height), kCVPixelFormatType_32BGRA, nil, &buffer)
        let full = try #require(buffer)
        CVPixelBufferLockBaseAddress(full, [])
        memset(CVPixelBufferGetBaseAddress(full), Int32(colour.rawValue), CVPixelBufferGetDataSize(full))
        CVPixelBufferUnlockBaseAddress(full, [])
        if sound {
            let samples = Int(seconds * 44_100)
            let format = try #require(AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 44_100, channels: 1, interleaved: true))
            var block: CMBlockBuffer?
            CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: samples * 2, blockAllocator: nil, customBlockSource: nil,
                                               offsetToData: 0, dataLength: samples * 2, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block)
            let tone = (0..<samples).map { Int16(8000 * sin(Double($0) * 440 * 2 * .pi / 44_100)) }
            let bytes = try #require(block)
            CMBlockBufferReplaceDataBytes(with: tone, blockBuffer: bytes, offsetIntoDestination: 0, dataLength: samples * 2)
            var sample: CMSampleBuffer?
            CMAudioSampleBufferCreateReadyWithPacketDescriptions(allocator: nil, dataBuffer: bytes, formatDescription: format.formatDescription,
                                                                 sampleCount: samples, presentationTimeStamp: .zero, packetDescriptions: nil, sampleBufferOut: &sample)
            voice.append(try #require(sample))
            voice.markAsFinished()
        }
        for i in 0..<Int(seconds * 30) {
            while !picture.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(2)) }
            frames.append(full, withPresentationTime: CMTime(value: CMTimeValue(i), timescale: 30))
        }
        picture.markAsFinished()
        writer.endSession(atSourceTime: CMTime(value: CMTimeValue(seconds * 30), timescale: 30))
        await writer.finishWriting()
        #expect(writer.status == .completed)
        return file
    }

    private func join(_ shots: [URL]) async throws -> URL {
        let file = folder.appendingPathComponent("bite-\(UUID().uuidString).mp4")
        try await BiteJoin.join(shots, to: file)
        shots.forEach { try? FileManager.default.removeItem(at: $0) }
        return file
    }

    /// How light the picture is, 0 to 255, near two opposite corners and in the middle.
    private func light(_ file: URL, at seconds: Double) async throws -> [Double] {
        let maker = AVAssetImageGenerator(asset: AVURLAsset(url: file))
        maker.requestedTimeToleranceBefore = .zero
        maker.requestedTimeToleranceAfter = .zero
        let image = try await maker.image(at: CMTime(seconds: seconds, preferredTimescale: 600)).image
        #expect(image.width == 720 && image.height == 1280)
        var pixels = [UInt8](repeating: 0, count: 720 * 1280)
        let page = try #require(CGContext(data: &pixels, width: 720, height: 1280, bitsPerComponent: 8, bytesPerRow: 720,
                                          space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue))
        page.draw(image, in: CGRect(x: 0, y: 0, width: 720, height: 1280))
        return [pixels[720 * 5 + 5], pixels[720 * 640 + 360], pixels[720 * 1274 + 714]].map(Double.init)
    }

    /// How loud it is in half seconds.
    private func loud(_ file: URL) async throws -> [Double] {
        let asset = AVURLAsset(url: file)
        let track = try #require(try await asset.loadTracks(withMediaType: .audio).first)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false, AVSampleRateKey: 8000, AVNumberOfChannelsKey: 1,
        ])
        reader.add(output)
        reader.startReading()
        var all: [Int16] = []
        while let sample = output.copyNextSampleBuffer() {
            guard let block = CMSampleBufferGetDataBuffer(sample) else { continue }
            var part = [Int16](repeating: 0, count: CMBlockBufferGetDataLength(block) / 2)
            CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: part.count * 2, destination: &part)
            all += part
        }
        return stride(from: 0, to: all.count, by: 4000).map { at in
            let part = all[at..<min(at + 4000, all.count)]
            return part.reduce(0) { $0 + abs(Double($1)) } / Double(part.count)
        }
    }

    @Test func shotsAreInOrder_uprightAndFilling() async throws {
        // The second is as the front camera or another phone may do it: already upright, in another shape.
        let file = try await join([
            try await shot(.dark, seconds: 1),
            try await shot(.light, seconds: 1.5, size: CGSize(width: 1080, height: 1440), turned: false),
            try await shot(.middle, seconds: 1),
        ])
        defer { try? FileManager.default.removeItem(at: file) }
        for (at, wanted) in [(0.5, 40.0), (1.75, 210), (3.0, 120)] {
            for spot in try await light(file, at: at) { #expect(abs(spot - wanted) < 25, "at \(at): \(spot)") }
        }
        let asset = AVURLAsset(url: file)
        #expect(abs(try await asset.load(.duration).seconds - 3.5) < 0.1)
        let picture = try #require(try await asset.loadTracks(withMediaType: .video).first)
        #expect(try await picture.load(.preferredTransform) == .identity)
        #expect(try await picture.load(.formatDescriptions).first?.mediaSubType == .h264)
    }

    @Test func aShotWithoutTheMicrophoneIsSilent_andTheNextStaysInStep() async throws {
        let file = try await join([
            try await shot(.dark, seconds: 1, sound: false),
            try await shot(.light, seconds: 1),
            try await shot(.dark, seconds: 1, sound: false),
        ])
        defer { try? FileManager.default.removeItem(at: file) }
        let heard = try await loud(file)
        #expect(heard.count >= 4)
        #expect(heard.prefix(2).allSatisfy { $0 < 200 }, "\(heard)")
        #expect(heard.dropFirst(2).prefix(2).allSatisfy { $0 > 1500 }, "\(heard)")
        #expect(heard.dropFirst(5).allSatisfy { $0 < 200 }, "\(heard)")
    }

    @Test func withoutAnySoundThereIsNoSoundTrack() async throws {
        let file = try await join([try await shot(.dark, seconds: 1, sound: false)])
        defer { try? FileManager.default.removeItem(at: file) }
        #expect(try await AVURLAsset(url: file).loadTracks(withMediaType: .audio).isEmpty)
    }

    @Test func theLocationStaysBehind_andTheCleanerTakesTheFile() async throws {
        let marked = try await shot(.dark, seconds: 1, location: true)
        #expect(try Data(contentsOf: marked).range(of: Data("+48.8584".utf8)) != nil, "the shot has none to lose")
        let file = try await join([marked])
        defer { try? FileManager.default.removeItem(at: file) }
        let data = try Data(contentsOf: file)
        #expect(data.range(of: Data("+48.8584".utf8)) == nil)
        #expect(try await VideoLocationCleaner.cleanInBackground(data).count == data.count)
    }

    @Test func neverLongerThanAllowed() async throws {
        let file = try await join([try await shot(.dark, seconds: 9), try await shot(.light, seconds: 8), try await shot(.middle, seconds: 1)])
        defer { try? FileManager.default.removeItem(at: file) }
        #expect(abs(try await AVURLAsset(url: file).load(.duration).seconds - 15) < 0.1)
        #expect(try Data(contentsOf: file).count < 10_000_000)
        #expect(try await light(file, at: 14.8)[1] > 180, "the third shot was let in")
    }

    @Test func aBrokenShotThrows_andLeavesNoFile() async throws {
        let bad = folder.appendingPathComponent("bad-\(UUID().uuidString).mov")
        try Data("not a video".utf8).write(to: bad)
        let good = try await shot(.dark, seconds: 1)
        let file = folder.appendingPathComponent("bite-\(UUID().uuidString).mp4")
        await #expect(throws: (any Error).self) { try await BiteJoin.join([good, bad], to: file) }
        #expect(!FileManager.default.fileExists(atPath: file.path))
        #expect(FileManager.default.fileExists(atPath: good.path), "the shots must stay")
    }

    @Test func stoppingLeavesNoFile_wheneverItComes() async throws {
        let good = try await shot(.dark, seconds: 8)
        for wait in [0, 5, 20, 60, 150] {
            let file = folder.appendingPathComponent("bite-\(UUID().uuidString).mp4")
            let work = Task { try await BiteJoin.join([good], to: file) }
            try await Task.sleep(for: .milliseconds(wait))
            work.cancel()
            await #expect(throws: CancellationError.self, "after \(wait) ms") { try await work.value }
            #expect(!FileManager.default.fileExists(atPath: file.path))
        }
    }

    /// A folder that isn't there stands in for a full phone: the reason has to come through.
    @Test func whenItCantBeWrittenTheReasonIsGiven() async throws {
        let good = try await shot(.dark, seconds: 1)
        let file = folder.appendingPathComponent("missing-\(UUID().uuidString)/bite.mp4")
        do {
            try await BiteJoin.join([good], to: file)
            Issue.record("it was written")
        } catch {
            #expect(!(error is BiteJoin.Failure), "only says that it failed: \(error)")
        }
    }

    /// Halfway through a full phone. Needs a tiny disk of its own, so it only runs when it's given
    /// one: `TEST_RUNNER_BITE_FULL_DISK=<folder on it>`, with about 100 KB free.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["BITE_FULL_DISK"] != nil))
    func aFullPhoneSaysSo_andLeavesNoFile() async throws {
        let disk = try #require(ProcessInfo.processInfo.environment["BITE_FULL_DISK"])
        let good = try await shot(.dark, seconds: 14)
        let file = URL(fileURLWithPath: disk).appendingPathComponent("bite.mp4")
        do {
            try await BiteJoin.join([good], to: file)
            Issue.record("it fitted")
        } catch {
            #expect(!(error is BiteJoin.Failure) && !(error is CancellationError), "\(error)")
            var all = [error as NSError]
            while let next = all.last?.userInfo[NSUnderlyingErrorKey] as? NSError { all.append(next) }
            #expect(all.contains { $0.code == AVError.diskFull.rawValue || $0.code == Int(ENOSPC) || $0.code == NSFileWriteOutOfSpaceError }, "\(all)")
        }
        #expect(!FileManager.default.fileExists(atPath: file.path))
        #expect(FileManager.default.fileExists(atPath: good.path))
    }
}
