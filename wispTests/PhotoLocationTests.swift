import CoreGraphics
import Foundation
import ImageIO
import Testing
import UIKit
import UniformTypeIdentifiers
@testable import wisp

/// Every photo in Resources/photo has the same made-up location (40.6892, -74.0445)
/// in its camera details, XMP or a comment, and all but the GIF are on their side.
@MainActor
struct PhotoLocationTests {
    private static let resources = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().appendingPathComponent("Resources")

    static func photo(_ name: String) throws -> Data {
        try Data(contentsOf: resources.appendingPathComponent("photo/\(name)"))
    }

    // MARK: - What a photo holds

    private static func source(_ data: Data) throws -> CGImageSource {
        try #require(CGImageSourceCreateWithData(data as CFData, nil))
    }

    private static func properties(_ data: Data, _ frame: Int = 0) throws -> [CFString: Any] {
        try #require(CGImageSourceCopyPropertiesAtIndex(try source(data), frame, nil) as? [CFString: Any])
    }

    static func hasLocation(_ data: Data) throws -> Bool {
        let words = ["GPSLatitude", "40.6892", "40,41", "TestCam"]
        if words.contains(where: { data.range(of: Data($0.utf8)) != nil }) { return true }
        return try (0..<CGImageSourceGetCount(source(data))).contains {
            try properties(data, $0)[kCGImagePropertyGPSDictionary] != nil
        }
    }

    /// Each frame's pixels, with the colour profile applied.
    private static func pixels(_ data: Data) throws -> [[UInt8]] {
        let source = try source(data)
        return try (0..<CGImageSourceGetCount(source)).map { frame in
            let image = try #require(CGImageSourceCreateImageAtIndex(source, frame, nil))
            var out = [UInt8](repeating: 0, count: image.width * image.height * 4)
            let context = try #require(CGContext(
                data: &out, width: image.width, height: image.height, bitsPerComponent: 8,
                bytesPerRow: image.width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ))
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            return out
        }
    }

    private static func orientation(_ data: Data) throws -> Int {
        try properties(data)[kCGImagePropertyOrientation] as? Int ?? 1
    }

    private static func frameTimes(_ data: Data) throws -> [Double] {
        let keys: [(CFString, CFString)] = [
            (kCGImagePropertyGIFDictionary, kCGImagePropertyGIFDelayTime),
            (kCGImagePropertyPNGDictionary, kCGImagePropertyAPNGDelayTime),
            (kCGImagePropertyWebPDictionary, kCGImagePropertyWebPDelayTime)
        ]
        return try (0..<CGImageSourceGetCount(source(data))).map { frame in
            let props = try properties(data, frame)
            return keys.compactMap { (props[$0.0] as? [CFString: Any])?[$0.1] as? Double }.first ?? 0
        }
    }

    /// A photo made here, with the made-up location in its camera details.
    private static func made(_ type: UTType, side: Int, quality: Double, noise: Bool = false) throws -> Data {
        var seed: UInt64 = 1
        var raw = [UInt8](repeating: 255, count: side * side * 4)
        for i in raw.indices where i % 4 != 3 {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            raw[i] = noise ? UInt8(seed >> 56) : UInt8(i / 4 % side * 255 / side)
        }
        let context = try #require(CGContext(
            data: &raw, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        let out = NSMutableData()
        let file = try #require(CGImageDestinationCreateWithData(out, type.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(file, try #require(context.makeImage()), [
            kCGImageDestinationLossyCompressionQuality: quality,
            kCGImagePropertyOrientation: 6,
            kCGImagePropertyGPSDictionary: [
                kCGImagePropertyGPSLatitude: 40.6892, kCGImagePropertyGPSLatitudeRef: "N",
                kCGImagePropertyGPSLongitude: 74.0445, kCGImagePropertyGPSLongitudeRef: "W"
            ]
        ] as CFDictionary)
        try #require(CGImageDestinationFinalize(file))
        return out as Data
    }

    // MARK: - Posts, recipes, profile pictures

    @Test(arguments: ["gps.jpg", "gps.png", "gps.webp", "gps-moving.gif", "gps-moving.png", "gps-moving.webp"])
    func losesItsLocationAndNothingElse(name: String) throws {
        let original = try Self.photo(name)
        #expect(try Self.hasLocation(original))

        let sent = try MediaCompressor.compressImage(data: original, mime: "image/unknown")
        #expect(try !Self.hasLocation(sent.data))
        #expect(sent.data.count < original.count)
        #expect(try Self.pixels(sent.data) == Self.pixels(original))
        #expect(try Self.orientation(sent.data) == Self.orientation(original))
        #expect(try Self.frameTimes(sent.data) == Self.frameTimes(original))
        #expect(try Self.source(sent.data).type == Self.source(original).type)
        if name.contains("moving") { #expect(try Self.pixels(sent.data).count == 3) }
    }

    /// Noise saved at low quality comes out larger when it's compressed again.
    @Test func aPhotoThatWouldGrowLosesItsLocation() throws {
        let original = try Self.made(.jpeg, side: 1200, quality: 0.3, noise: true)
        #expect(original.count > MediaCompressor.skipBelowBytes)
        let redrawn = try #require(UIImage(data: original)?.jpegData(compressionQuality: MediaCompressor.jpegQuality))
        #expect(redrawn.count > original.count)
        #expect(try Self.hasLocation(original))

        let sent = try MediaCompressor.compressImage(data: original, mime: "image/jpeg")
        #expect(try !Self.hasLocation(sent.data))
        #expect(try Self.pixels(sent.data) == Self.pixels(original))
        #expect(try Self.orientation(sent.data) == 6)
    }

    @Test func aLargePhotoLosesItsLocation() throws {
        let original = try Self.made(.jpeg, side: 3000, quality: 1, noise: true)
        let sent = try MediaCompressor.compressImage(data: original, mime: "image/jpeg")
        #expect(try !Self.hasLocation(sent.data))
        #expect(sent.data.count < original.count)
    }

    @Test func aHeicBecomesAJpegTheSameWayUp() throws {
        let original = try Self.made(.heic, side: 200, quality: 0.8)
        #expect(try Self.hasLocation(original))
        let sent = try PhotoLocationCleaner.clean(original)
        #expect(sent.mime == "image/jpeg")
        #expect(try !Self.hasLocation(sent.data))
        let before = try #require(UIImage(data: original)), after = try #require(UIImage(data: sent.data))
        #expect(after.size == before.size)
        #expect(after.imageOrientation == before.imageOrientation)
    }

    // MARK: - What can't be cleaned

    @Test func refusesWhatItCannotClean() throws {
        let gif = try Self.photo("gps-moving.gif"), webp = try Self.photo("gps-moving.webp")
        let png = try Self.photo("gps-moving.png")
        for data in [Data(), Data("not a photo".utf8), gif.prefix(gif.count / 2),
                     webp.prefix(webp.count / 2), png.prefix(png.count / 2)] {
            #expect(throws: PhotoLocationCleaner.Uncleanable.self) {
                try MediaCompressor.compressImage(data: Data(data), mime: "image/jpeg")
            }
        }
    }

    /// Cut short after its first frame, a moving picture reads as a still one.
    @Test func aLargeMovingPngIsWholeOrRefused() throws {
        let frame = try #require(CGImageSourceCreateImageAtIndex(
            try Self.source(try Self.made(.png, side: 400, quality: 1, noise: true)), 0, nil))
        let out = NSMutableData()
        let file = try #require(CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 3, nil))
        for _ in 0..<3 {
            CGImageDestinationAddImage(file, frame, [
                kCGImagePropertyPNGDictionary: [kCGImagePropertyAPNGDelayTime: 0.1]
            ] as CFDictionary)
        }
        try #require(CGImageDestinationFinalize(file))
        let moving = out as Data

        #expect(try Self.pixels(MediaCompressor.compressImage(data: moving, mime: "image/png").data).count == 3)
        for percent in stride(from: 4, through: 96, by: 4) {
            let cut = Data(moving.prefix(moving.count * percent / 100))
            #expect(throws: PhotoLocationCleaner.Uncleanable.self, "cut at \(percent)%, \(cut.count) bytes") {
                try MediaCompressor.compressImage(data: cut, mime: "image/png")
            }
        }
    }

    /// Swift stops the app on a bad read, so damage must end in an error or a clean photo.
    @Test func neverCrashesOnRandomDamage() throws {
        var seed = 1
        func random(_ n: Int) -> Int {
            seed = seed * 16807 % 2147483647
            return seed % n
        }
        for name in ["gps.jpg", "gps.png", "gps.webp", "gps-moving.gif", "gps-moving.png", "gps-moving.webp"] {
            let original = try Self.photo(name)
            for _ in 0..<150 {
                var damaged = original
                // Mostly near the front, where the lengths and names are.
                for _ in 0..<3 { damaged[random(min(damaged.count, 600))] = UInt8(random(256)) }
                damaged = damaged.prefix(damaged.count - random(3) * random(damaged.count / 3))
                if let out = try? PhotoLocationCleaner.clean(damaged) {
                    #expect(try !Self.hasLocation(out.data))
                }
            }
        }
    }
}

private extension CGImageSource {
    var type: String? { CGImageSourceGetType(self) as String? }
}

/// The real direct message path, up to the upload. The server is a stub, and with
/// nobody else in the conversation nothing is published.
@MainActor
struct DmMediaLocationTests {
    private func makeKeypair() throws -> Keypair {
        let key = Schnorr.randomPrivkey()
        return Keypair(privkey: Hex.encode(key), pubkey: Hex.encode(try Schnorr.xonlyPubkey(privkey32: key)))
    }

    /// What the person receiving it would open, or the error shown instead.
    private func send(_ picked: PickedMedia, retrying: Bool = false) async throws -> (file: Data?, mime: String?, error: String?) {
        let keypair = try makeKeypair()
        let host = "\(UUID().uuidString.lowercased()).upload.test"
        BlossomServerList.save(servers: ["https://\(host)"], for: keypair.pubkey)
        URLProtocol.registerClass(UploadStub.self)
        defer {
            URLProtocol.unregisterClass(UploadStub.self)
            UserDefaults.standard.removeObject(forKey: "blossom_servers_\(keypair.pubkey)")
        }
        // Its own store: Notifications lists what's in the shared one.
        let viewModel = DmConversationViewModel(keypair: keypair, participants: [], repo: DmRepository())
        viewModel.sendFile(picked)
        try await finished(viewModel)
        if retrying {
            viewModel.retry(try #require(viewModel.messages.first))
            #expect(viewModel.sendError == nil)
            try await finished(viewModel)
        }

        guard let uploaded = UploadStub.body(host: host) else { return (nil, nil, viewModel.sendError) }
        let file = try #require(viewModel.outgoing.values.first?.fileMetadata)
        return (
            try EncryptedMedia.decryptFile(uploaded, keyHex: file.keyHex, nonceHex: file.nonceHex),
            file.mimeType, viewModel.sendError
        )
    }

    private func finished(_ viewModel: DmConversationViewModel) async throws {
        let deadline = Date().addingTimeInterval(20)
        while viewModel.sendError == nil, Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
    }

    private func picked(_ data: Data, _ mime: String, video: URL? = nil) -> PickedMedia {
        PickedMedia(data: data, sourceURL: video, mime: mime, dim: CGSize(width: 96, height: 64), durationSec: nil)
    }

    @Test(arguments: [("gps.jpg", "image/jpeg"), ("gps-moving.gif", "image/gif"), ("gps-moving.webp", "image/webp")])
    func aPhotoHasNoLocation(name: String, mime: String) async throws {
        let original = try PhotoLocationTests.photo(name)
        let sent = try await send(picked(original, mime))
        let file = try #require(sent.file)
        #expect(sent.mime == mime)
        #expect(try !PhotoLocationTests.hasLocation(file))
    }

    @Test func aVideoHasNoLocation() async throws {
        let clip = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Resources/video/gps-track.mov")
        #expect(try Data(contentsOf: clip).range(of: Data("+40.6892".utf8)) != nil)
        let sent = try await send(picked(Data(), "video/quicktime", video: clip))
        let file = try #require(sent.file)
        #expect(file.range(of: Data("40.6892".utf8)) == nil)
        #expect(sent.mime == "video/quicktime")
    }

    @Test func whatCannotBeCleanedIsNotSent() async throws {
        let photo = try await send(picked(Data("not a photo".utf8), "image/jpeg"), retrying: true)
        #expect(photo.file == nil)
        #expect(photo.error == PhotoLocationCleaner.Uncleanable.message)

        let clip = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).mov")
        try Data("not a video".utf8).write(to: clip)
        defer { try? FileManager.default.removeItem(at: clip) }
        let video = try await send(picked(Data(), "video/quicktime", video: clip), retrying: true)
        #expect(video.file == nil)
        #expect(video.error == VideoLocationCleaner.Uncleanable.message)
    }
}

/// Keeps what is uploaded to `*.upload.test` and answers like a media server.
private final class UploadStub: URLProtocol {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var bodies: [String: Data] = [:]

    static func body(host: String) -> Data? { lock.withLock { bodies[host] } }

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host?.hasSuffix(".upload.test") == true
    }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        var body = request.httpBody ?? Data()
        if let stream = request.httpBodyStream {
            stream.open()
            var chunk = [UInt8](repeating: 0, count: 65536)
            while case let count = stream.read(&chunk, maxLength: chunk.count), count > 0 { body += chunk[..<count] }
            stream.close()
        }
        let url = request.url!
        Self.lock.withLock { Self.bodies[url.host!] = body }
        client?.urlProtocol(self, didReceive: HTTPURLResponse(
            url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(#"{"url":"https://upload.test/file"}"#.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}
