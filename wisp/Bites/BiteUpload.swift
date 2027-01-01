import AVFoundation
import Synchronization
import UIKit

/// Gets a Bite's video ready and puts it on a server. `BlossomClient` can't be used for the video:
/// it doesn't report progress, gives up after two minutes however well it goes, and doesn't say
/// whether the server changed the file.
nonisolated enum BiteUpload {
    /// Why a video can't be used. Another try with the same one gives the same answer, except
    /// after `notTaken`: none of the creator's servers took it.
    /// `missing`: it was here, and isn't anymore. `unopened`: the phone didn't hand it over.
    enum Problem: Error, Equatable { case notTaken, missing, unopened, type, size, length, unreadable, location }
    enum Failure: Error {
        case notSigned, stalled, refused(Int), badAnswer, noServer

        /// It answered, so the connection isn't the problem.
        var isTheServers: Bool {
            switch self {
            case .refused, .badAnswer, .noServer: true
            case .notSigned, .stalled: false
            }
        }
    }

    /// A video without its location: the only kind that's uploaded.
    struct Ready: Sendable {
        let bytes: Data
        let mime: String
        let seconds: Double
        let size: CGSize?
    }

    static let mostBytes = 50 * 1024 * 1024
    /// A slow connection can take a while, and the server checks the date when it's done.
    private static let signedFor = 60 * 60
    private static let posterEdge = 720.0
    private static let posterWait = 30.0

    // MARK: - Getting it ready

    /// Checks and cleans a copy. The file stays as it is, and nothing is uploaded.
    static func prepare(_ file: URL) async throws -> Ready {
        // Asked of the disk: a `URL` can remember an older size.
        guard let bytes = try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int else { throw Problem.missing }
        guard bytes <= mostBytes else { throw Problem.size }
        let work = Task.detached(priority: .userInitiated) {
            guard let data = try? Data(contentsOf: file) else { throw Problem.missing }
            guard data.count <= mostBytes else { throw Problem.size }
            let mime = try Self.mime(of: data)
            let (seconds, size) = try await look(at: file)
            guard !BiteRules.tooLong(seconds) else { throw Problem.length }
            guard let clean = try? VideoLocationCleaner.clean(data) else { throw Problem.location }
            return Ready(bytes: clean, mime: mime, seconds: seconds, size: size)
        }
        return try await work.value
    }

    /// By what's in the file: the name can say anything.
    static func mime(of data: Data) throws -> String {
        let start = [UInt8](data.prefix(12))
        func text(_ range: Range<Int>) -> String { start.count >= range.upperBound ? String(decoding: start[range], as: UTF8.self) : "" }
        guard ["ftyp", "moov", "mdat", "wide", "free", "skip", "pnot"].contains(text(4..<8)) else { throw Problem.type }
        // Files from before there was an `ftyp` are QuickTime.
        return text(4..<8) != "ftyp" || text(8..<12) == "qt  " ? "video/quicktime" : "video/mp4"
    }

    private static func look(at file: URL) async throws -> (Double, CGSize?) {
        let asset = AVURLAsset(url: file)
        guard let seconds = try? await asset.load(.duration).seconds, seconds.isFinite, seconds > 0,
              let track = try? await asset.loadTracks(withMediaType: .video).first else { throw Problem.unreadable }
        guard let (natural, turn) = try? await track.load(.naturalSize, .preferredTransform) else { return (seconds, nil) }
        let shown = CGRect(origin: .zero, size: natural).applying(turn).size
        return (seconds, shown.width >= 1 && shown.height >= 1 ? shown : nil)
    }

    // MARK: - Sending it

    /// Tries the servers in turn. `authorization` is the header for all of them.
    /// `onProgress` gets 0 to 1, and starts again with the next server.
    static func upload(
        _ video: Ready, to servers: [String], authorization: String, with session: URLSession = .shared,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> BiteDraft.Video {
        let hash = BlossomClient.sha256Hex(video.bytes)
        var failure: Error = Failure.noServer
        for server in servers {
            // Not `/media`, which makes another file of it.
            guard let url = URL(string: server.trimmingCharacters(in: ["/"]) + "/upload"), url.scheme?.lowercased() == "https" else { continue }
            var request = URLRequest(url: url)
            request.httpMethod = "PUT"
            request.setValue(authorization, forHTTPHeaderField: "Authorization")
            request.setValue(video.mime, forHTTPHeaderField: "Content-Type")
            do {
                let answer = try await send(video.bytes, request, with: session, onProgress: onProgress)
                return try stored(video, hash: hash, answer: answer)
            } catch {
                try Task.checkCancellation()
                failure = error
            }
        }
        throw failure
    }

    /// What the server made of it, which can differ from what was sent.
    static func stored(_ video: Ready, hash: String, answer: Data) throws -> BiteDraft.Video {
        guard let said = try? JSONSerialization.jsonObject(with: answer) as? [String: Any],
              let url = said["url"] as? String, isSecure(url) else { throw Failure.badAnswer }
        let size = (said["size"] as? Int).flatMap { $0 > 0 ? $0 : nil }
        return BiteDraft.Video(
            url: url, mime: servedType(said["type"] as? String, url: url, sent: video.mime), size: size ?? video.bytes.count, seconds: video.seconds,
            width: video.size.map { Int($0.width.rounded()) }, height: video.size.map { Int($0.height.rounded()) },
            hash: (said["sha256"] as? String)?.lowercased() == hash ? hash : nil
        )
    }

    private static func servedType(_ said: String?, url: String, sent: String) -> String {
        if let said = said?.lowercased(), said.range(of: #"^video/[a-z0-9_.+-]+$"#, options: .regularExpression) != nil { return said }
        switch URL(string: url)?.pathExtension.lowercased() {
        case "mp4": return "video/mp4"
        case "mov": return "video/quicktime"
        default: return sent
        }
    }

    private static func isSecure(_ url: String) -> Bool {
        guard !url.contains(where: \.isWhitespace), let parts = URL(string: url) else { return false }
        return parts.scheme?.lowercased() == "https" && parts.host()?.isEmpty == false
    }

    private static func send(
        _ bytes: Data, _ request: URLRequest, with session: URLSession, onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> Data {
        var request = request
        // `watch` decides when it's taking too long.
        request.timeoutInterval = 60 * 60
        let (asked, watch) = (request, BiteUploadWatch(onProgress))
        return try await withThrowingTaskGroup(of: Data.self) { group in
            group.addTask {
                let (data, response) = try await session.upload(for: asked, from: bytes, delegate: watch)
                let code = (response as? HTTPURLResponse)?.statusCode ?? 0
                guard (200..<300).contains(code) else { throw Failure.refused(code) }
                return data
            }
            group.addTask {
                while !watch.isStalled {
                    try await Task.sleep(for: .seconds(1))
                    watch.tick()
                }
                throw Failure.stalled
            }
            defer { group.cancelAll() }
            return try await group.next()!
        }
    }

    // MARK: - All of it, for an account

    @MainActor
    static func upload(_ file: URL, by keypair: Keypair, onProgress: @escaping @Sendable (Double) -> Void) async throws -> BiteDraft.Video {
        let video = try await prepare(file)
        let servers = await BlossomServerList.refresh(for: keypair.pubkey)
        try Task.checkCancellation()
        let hash = BlossomClient.sha256Hex(video.bytes)
        guard let authorization = await BlossomClient.makeUploadAuthHeader(keypair: keypair, sha256Hex: hash, expirationOffset: signedFor) else {
            throw Failure.notSigned
        }
        // A signer app can take a minute.
        try Task.checkCancellation()
        do {
            return try await upload(video, to: servers, authorization: authorization, onProgress: onProgress)
        } catch let failure as Failure where failure.isTheServers {
            throw Problem.notTaken
        }
    }

    /// A still from just after the start, on the same servers. A Bite is fine without one, so it's
    /// left out when it fails or takes long.
    @MainActor
    static func poster(of file: URL, by keypair: Keypair) async -> String? {
        await within(posterWait) {
            guard let still = await Self.still(of: file), !Task.isCancelled else { return nil }
            let servers = BlossomServerList.cached(for: keypair.pubkey)
            guard let url = try? await BlossomClient.upload(bytes: still, mime: "image/jpeg", servers: servers, keypair: keypair).url else { return nil }
            return isSecure(url) ? url : nil
        }
    }

    static func still(of file: URL) async -> Data? {
        let asset = AVURLAsset(url: file)
        guard let length = try? await asset.load(.duration).seconds, length.isFinite else { return nil }
        let maker = AVAssetImageGenerator(asset: asset)
        maker.appliesPreferredTrackTransform = true
        maker.maximumSize = CGSize(width: posterEdge, height: posterEdge)
        guard let image = try? await maker.image(at: CMTime(seconds: min(0.5, length / 2), preferredTimescale: 600)).image else { return nil }
        return UIImage(cgImage: image).jpegData(compressionQuality: 0.8)
    }

    /// Nil when it takes longer, also when the work doesn't stop: a signer app may never answer.
    @MainActor
    static func within(_ seconds: Double, _ work: @escaping @MainActor () async -> String?) async -> String? {
        let (answers, answer) = AsyncStream.makeStream(of: String?.self)
        let working = Task { answer.yield(await work()) }
        let clock = Task {
            try? await Task.sleep(for: .seconds(seconds))
            answer.yield(nil)
        }
        defer {
            working.cancel()
            clock.cancel()
        }
        // Ends without an answer when this task is cancelled.
        for await first in answers { return first }
        return nil
    }
}

/// Follows one upload: how far it is, and whether it still moves. Counts ticks, not time, so the
/// time the app was suspended doesn't count.
nonisolated final class BiteUploadWatch: NSObject, URLSessionTaskDelegate, Sendable {
    /// Seconds in which nothing moved.
    static let longest = 30
    /// Once it's all sent, the server may take a while to process it.
    static let longestAnswer = 120

    private let state = Mutex((idle: 0, isSent: false))
    private let onProgress: @Sendable (Double) -> Void

    init(_ onProgress: @escaping @Sendable (Double) -> Void) { self.onProgress = onProgress }

    var isStalled: Bool { state.withLock { $0.idle >= ($0.isSent ? Self.longestAnswer : Self.longest) } }

    /// Once a second.
    func tick() { state.withLock { $0.idle += 1 } }

    func moved(_ sent: Int64, of all: Int64) {
        state.withLock { $0 = (0, all > 0 && sent >= all) }
        if all > 0 { onProgress(min(1, Double(sent) / Double(all))) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64, totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
        moved(totalBytesSent, of: totalBytesExpectedToSend)
    }
}
