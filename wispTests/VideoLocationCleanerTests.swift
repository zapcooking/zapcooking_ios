import AVFoundation
import Foundation
import Testing
@testable import wisp

/// The website's cleaner has the same tests, and more of them
/// (`src/lib/video/cleanMp4.test.ts`). The two clips come from there:
/// gps-track.mov has a made-up location (40.6892, -74.0445) in its metadata and
/// in a timed metadata track, the way an iPhone writes it. plain.mp4 has none.
@MainActor
struct VideoLocationCleanerTests {
    private static let folder = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().appendingPathComponent("Resources/video")
    private let mov = try! Data(contentsOf: folder.appendingPathComponent("gps-track.mov"))
    private let mp4 = try! Data(contentsOf: folder.appendingPathComponent("plain.mp4"))
    private let place = Data("+40.6892-074.0445/".utf8)

    private func has(_ data: Data, _ text: String) -> Bool {
        data.range(of: text.data(using: .isoLatin1)!) != nil
    }

    private func box(_ type: String, _ body: Data) -> Data {
        withUnsafeBytes(of: UInt32(8 + body.count).bigEndian) { Data($0) }
            + type.data(using: .isoLatin1)! + body
    }

    /// Add a box to the end of `moov` (last in the file, so no offset changes).
    private func inMovie(_ source: Data, _ extra: Data) -> Data {
        let at = source.range(of: Data("moov".utf8), options: .backwards)!.lowerBound - 4
        let size = UInt32(source.count - at + extra.count)
        var out = source + extra
        out.replaceSubrange(at..<(at + 4), with: withUnsafeBytes(of: size.bigEndian) { Data($0) })
        return out
    }

    private func expectRefused(_ data: Data) {
        #expect(throws: VideoLocationCleaner.Uncleanable.self) {
            try VideoLocationCleaner.clean(data)
        }
    }

    @Test func removesAnIPhoneLocationAndItsTrack() async throws {
        #expect(has(mov, "+40.6892-074.0445"))
        let out = try VideoLocationCleaner.clean(mov)
        for text in ["40.6892", "074.0445", "ISO6709", "quicktime.location"] {
            #expect(!has(out, text))
        }
        #expect(out.count == mov.count)
        #expect(try VideoLocationCleaner.clean(out) == out)
        #expect(try await mediaTypes(out) == [.video])
    }

    @Test func leavesACleanVideoPlayable() async throws {
        let out = try VideoLocationCleaner.clean(mp4)
        #expect(out.count == mp4.count)
        #expect(try await mediaTypes(out).contains(.video))
    }

    @Test func removesOtherWaysOfStoringIt() throws {
        let extras = [
            box("udta", box("\u{a9}xyz", Data([0, 18, 0x15, 0xc7]) + place)),
            box("udta", box("loci", Data(count: 4) + place)),
            box("uuid", Data(count: 16) + Data("<exif:GPSLatitude>40.6892".utf8)),
            box("free", place),
            box("gps0", place),
        ]
        for extra in extras {
            let dirty = inMovie(mp4, extra)
            #expect(has(dirty, "40.6892"))
            #expect(!has(try VideoLocationCleaner.clean(dirty), "40.6892"))
        }
        let unused = try VideoLocationCleaner.clean(mp4 + box("mdat", place))
        #expect(!has(unused, "40.6892"))
    }

    @Test func refusesWhatItCannotClean() {
        expectRefused(Data())
        expectRefused(Data([0x1a, 0x45, 0xdf, 0xa3, 1, 0, 0, 0, 0, 0, 0, 0x1f]))
        expectRefused(mp4 + box("moof", Data()))
        for part in [0.1, 0.4, 0.7, 0.95] {
            expectRefused(mov.prefix(Int(Double(mov.count) * part)))
        }
        // A location inside the picture data, where nothing can be removed safely.
        var hidden = mp4
        let at = mp4.range(of: Data("mdat".utf8))!.lowerBound + 40
        hidden.replaceSubrange(at..<(at + 6), with: Data("$GPGGA".utf8))
        expectRefused(hidden)
    }

    /// Swift stops the app on a bad read, so damage must always end in an error.
    @Test func neverCrashesOnRandomDamage() {
        var seed = 1
        func random(_ n: Int) -> Int {
            seed = seed * 16807 % 2147483647
            return seed % n
        }
        for _ in 0..<1000 {
            var damaged = mov
            for _ in 0..<4 { damaged[random(damaged.count)] = UInt8(random(256)) }
            if let out = try? VideoLocationCleaner.clean(damaged) {
                #expect(!has(out, "+40.6892-074.0445"))
            }
        }
    }

    /// The whole step a post goes through, with the real export.
    @Test func aPostedVideoHasNoLocation() async throws {
        let result = try await MediaCompressor.compressVideo(
            sourceURL: Self.folder.appendingPathComponent("gps-track.mov")
        )
        #expect(!has(result.data, "40.6892"))
        #expect(!has(result.data, "loci"))
        #expect(try await mediaTypes(result.data) == [.video])
    }

    private func mediaTypes(_ data: Data) async throws -> [AVMediaType] {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(UUID().uuidString).mov")
        try data.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        return try await AVURLAsset(url: url).load(.tracks).map(\.mediaType)
    }
}
