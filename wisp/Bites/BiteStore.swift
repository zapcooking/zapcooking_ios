import AVFoundation
import CryptoKit
import Foundation
import UniformTypeIdentifiers

/// The clips kept on the phone, so a clip that loops, or is swiped back to, isn't downloaded
/// again. In the caches folder: the system may empty it, and it isn't backed up.
@MainActor
final class BiteStore {
    static let shared = BiteStore(folder: URL.cachesDirectory.appending(path: "Bites"))

    nonisolated struct Limits: Sendable {
        /// For everything kept. The clips used longest ago go first.
        var total = 250 << 20
        /// A larger clip isn't played. Ours are 50 MB at most.
        var clip = 100 << 20
    }

    private let folder: URL
    private let limits: Limits
    private let configuration: URLSessionConfiguration
    private let retryAfter: TimeInterval
    private let write: BiteDownload.Write
    private static let unfinished = "part"

    init(
        folder: URL, limits: Limits = Limits(), configuration: URLSessionConfiguration = .ephemeral, retryAfter: TimeInterval = 3,
        write: @escaping BiteDownload.Write = { try $0.write(contentsOf: $1) }
    ) {
        self.folder = folder
        self.limits = limits
        self.configuration = configuration
        self.retryAfter = retryAfter
        self.write = write
        // Left behind when the app was closed during a download.
        for file in files() where file.pathExtension == Self.unfinished { try? FileManager.default.removeItem(at: file) }
    }

    /// A clip to play: from the phone if it's there, or downloaded once while it plays.
    /// Streams (HLS) come in many small files, and are left to the system. So is any clip when
    /// nothing can be saved: the phone may be full. `saving` is off once that was found out.
    func clip(_ variant: BiteVideo.Variant, saving: Bool = true) -> BiteClip? {
        guard let url = URL(string: variant.url), url.scheme?.lowercased() == "https" else { return nil }
        let streamed = BiteClip(asset: AVURLAsset(url: url), download: nil)
        if variant.isHls || !saving { return streamed }
        let file = file(for: variant)
        if FileManager.default.fileExists(atPath: file.path) {
            touch(file)
            return BiteClip(asset: AVURLAsset(url: file), download: nil)
        }
        // Every time: the system may have taken the folder away since.
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let download = BiteDownload(
            url, mime: variant.mime, to: file, part: folder.appending(path: "\(UUID().uuidString).\(Self.unfinished)"),
            limit: limits.clip, configuration: configuration, retryAfter: retryAfter, write: write
        ) { [weak self] in self?.trim() }
        return download.map { BiteClip(asset: $0.makeAsset(), download: $0) } ?? streamed
    }

    /// The kept file of a clip that couldn't be played. It may be an error page, so the next
    /// try downloads it again.
    func discard(_ variant: BiteVideo.Variant) {
        try? FileManager.default.removeItem(at: file(for: variant))
    }

    /// On a full logout: what was watched here leaves the phone. A download that's still
    /// running isn't kept either, because its file is gone.
    func clear() {
        for file in files() { try? FileManager.default.removeItem(at: file) }
    }

    /// The same address is always the same file. The system goes by the ending to tell what's in it.
    func file(for variant: BiteVideo.Variant) -> URL {
        let name = Data(SHA256.hash(data: Data(variant.url.utf8))).map { String(format: "%02x", $0) }.joined()
        let ending = variant.mime.hasPrefix("video/quicktime") ? "mov" : "mp4"
        return folder.appending(path: "\(name).\(ending)")
    }

    private func touch(_ file: URL) {
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: file.path)
    }

    private func files() -> [URL] {
        (try? FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey]
        )) ?? []
    }

    /// The clip on screen and the next one were used last, so they're never among those removed.
    private func trim() {
        let kept = files().filter { $0.pathExtension != Self.unfinished }.compactMap { file -> (url: URL, size: Int, used: Date)? in
            guard let values = try? file.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]) else { return nil }
            return (file, values.fileSize ?? 0, values.contentModificationDate ?? .distantPast)
        }.sorted { $0.used > $1.used }
        var total = 0
        for file in kept {
            total += file.size
            if total > limits.total { try? FileManager.default.removeItem(at: file.url) }
        }
    }
}

/// One address of a clip, ready for a player. Call `cancel` when it leaves the screen.
@MainActor
final class BiteClip {
    private(set) var asset: AVURLAsset
    private let download: BiteDownload?

    init(asset: AVURLAsset, download: BiteDownload?) {
        self.asset = asset
        self.download = download
    }

    /// Goes up as the clip downloads. Always zero for one that's on the phone already.
    var received: Int { download?.received ?? 0 }

    /// It ended because the file couldn't be written.
    var couldntSave: Bool { download?.couldntSave ?? false }

    /// The index says where everything is in the file. Without it no player can start.
    nonisolated enum Index { case coming, here, never }
    var index: Index { download?.index ?? .here }

    /// A new asset on the same download. One that failed doesn't try again.
    func renew() {
        if let download { asset = download.makeAsset() }
    }

    func cancel() { download?.cancel() }
}

/// Downloads one clip from start to end, and hands it to the player as it comes in. When the
/// connection is lost it goes on from the same place, so the player waits instead of failing.
/// Some clips have their index at the end. That part is fetched on the side as well, because
/// the player can't start without it, and doesn't wait long. What's kept is always the
/// download from start to end.
nonisolated final class BiteDownload: NSObject, @unchecked Sendable {
    /// Everything below is only touched on this queue. The player and the network both answer on it.
    private let queue = DispatchQueue(label: "bite-download", qos: .userInitiated)
    private let url: URL
    private let mime: String
    private let file: URL
    private let part: URL
    private let limit: Int
    private let retryAfter: TimeInterval
    private let onSaved: @MainActor @Sendable () -> Void
    typealias Write = @Sendable (FileHandle, Data) throws -> Void
    private let write: Write

    private let handle: FileHandle
    private var session: URLSession?
    private var pending: [AVAssetResourceLoadingRequest] = []
    private var have = 0
    /// Of everything, also what came twice. Never goes down.
    private var arrived = 0
    /// Nil until the server, or the end of the file, says.
    private var length: Int?
    private var serverMime: String?
    /// Says whether the file changed between two tries.
    private var tag: String?
    private var ended = false
    private var failure: Error?
    private var phoneIsFull = false

    /// Where the next part of the file begins, while looking for the index.
    private var nextPart: Int? = 0
    /// Where the end that has the index begins: a little before the index itself, see `block`.
    /// Nil until found, and when the index comes first.
    private var endStart: Int?
    /// Everything from `endStart`, once it's all there.
    private var endOfFile: Data?
    private var endTask: URLSessionDataTask?
    private var endSoFar = Data()
    /// This server can't send a part of the file, or sent one of another file.
    private var endRefused = false

    private let address: URL
    /// Players only ask us, and not the network, for an address they don't know.
    private static let scheme = "zapbite"
    private static let chunk = 256 << 10
    /// The player asks for the index from the start of the 16 KB block it's in, which is still in
    /// the pictures before it. A multiple of that, in case it ever asks in larger blocks.
    private static let block = 64 << 10
    /// An index is far smaller. A longer end than this comes with the rest.
    private static let longestEnd = 4 << 20

    init?(
        _ url: URL, mime: String, to file: URL, part: URL, limit: Int, configuration: URLSessionConfiguration,
        retryAfter: TimeInterval, write: @escaping Write, onSaved: @escaping @MainActor @Sendable () -> Void
    ) {
        guard var address = URLComponents(url: url, resolvingAgainstBaseURL: false),
              FileManager.default.createFile(atPath: part.path, contents: nil),
              let handle = try? FileHandle(forUpdating: part) else { return nil }
        address.scheme = Self.scheme
        guard let own = address.url else { return nil }
        self.url = url
        self.mime = mime
        self.file = file
        self.part = part
        self.limit = limit
        self.handle = handle
        self.retryAfter = retryAfter
        self.onSaved = onSaved
        self.write = write
        self.address = own
        super.init()

        let callbacks = OperationQueue()
        callbacks.underlyingQueue = queue
        callbacks.maxConcurrentOperationCount = 1
        // The session holds on to this until it's told to end.
        session = URLSession(configuration: configuration, delegate: self, delegateQueue: callbacks)
        queue.async { self.start() }
    }

    func makeAsset() -> AVURLAsset {
        let asset = AVURLAsset(url: address)
        asset.resourceLoader.setDelegate(self, queue: queue)
        return asset
    }

    var received: Int { queue.sync { arrived } }
    var couldntSave: Bool { queue.sync { phoneIsFull } }

    var index: BiteClip.Index {
        queue.sync {
            if ended { return failure == nil ? .here : .never }
            // Nothing is handed over before the length is known.
            return length == nil || nextPart != nil || (endStart != nil && endOfFile == nil) ? .coming : .here
        }
    }

    func cancel() {
        queue.async { self.end(CancellationError()) }
    }

    private func start() {
        guard !ended else { return }
        var request = URLRequest(url: url)
        if have > 0 {
            request.setValue("bytes=\(have)-", forHTTPHeaderField: "Range")
            if let tag { request.setValue(tag, forHTTPHeaderField: "If-Range") }
        }
        session?.dataTask(with: request).resume()
    }

    // MARK: - An index at the end

    /// Goes from part to part of an MP4 or QuickTime file, as they come in: each begins with its
    /// size and a name. Anything else isn't looked into.
    private func lookForIndex() {
        while let at = nextPart, let length {
            guard at + 8 <= length else { return nextPart = nil }
            guard have >= min(at + 16, length) else { return }
            guard (try? handle.seek(toOffset: UInt64(at))) != nil,
                  let head = try? handle.read(upToCount: min(16, length - at)), head.count >= 8 else { return nextPart = nil }
            func number(_ bytes: Range<Int>) -> UInt64 { head[bytes].reduce(0) { $0 << 8 | UInt64($1) } }
            let name = String(decoding: head[4..<8], as: UTF8.self)
            let short = number(0..<4)
            // 1: the size is too large for four bytes, and follows. 0: up to the end of the file.
            let size = short == 1 && head.count == 16 ? number(8..<16) : short
            guard at > 0 || ["ftyp", "wide", "free", "skip", "mdat"].contains(name),
                  name != "moov", size >= 8, size < UInt64(length - at) else { return nextPart = nil }
            nextPart = at + Int(size)
            if name == "mdat" {
                endStart = nextPart.map { $0 / Self.block * Self.block }
                nextPart = nil
                askForEnd()
            }
        }
    }

    private func askForEnd() {
        guard !ended, !endRefused, endTask == nil, endOfFile == nil, let length, let endStart,
              have < endStart, length - endStart <= Self.longestEnd else { return }
        var request = URLRequest(url: url)
        request.setValue("bytes=\(endStart)-", forHTTPHeaderField: "Range")
        endTask = session?.dataTask(with: request)
        endTask?.resume()
    }

    /// Only the end of the very same file will do.
    private func isOurEnd(_ answer: HTTPURLResponse) -> Bool {
        guard answer.statusCode == 206, let endStart, let length, Self.start(of: answer) == endStart,
              answer.value(forHTTPHeaderField: "ETag") == tag else { return false }
        return answer.value(forHTTPHeaderField: "Content-Range")?.split(separator: "/").last.flatMap { Int($0) } == length
    }

    private func endCompleted(_ error: Error?) {
        endTask = nil
        let got = endSoFar
        endSoFar = Data()
        if let length, let endStart, got.count == length - endStart {
            endOfFile = got
            serve()
        } else if error != nil {
            // The clip itself is still coming, with this at its end.
            queue.asyncAfter(deadline: .now() + retryAfter) { self.askForEnd() }
        }
    }

    /// False when the file changed after its end was fetched: then the player went by the wrong index.
    private var endStillFits: Bool {
        guard let endOfFile, let endStart else { return true }
        return (try? handle.seek(toOffset: UInt64(endStart))) != nil
            && (try? handle.read(upToCount: endOfFile.count)) == endOfFile
    }

    /// No more downloading. Without an error the whole clip is there, and is kept.
    private func end(_ error: Error?) {
        guard !ended else { return }
        ended = true
        failure = error
        session?.invalidateAndCancel()
        session = nil
        if error == nil {
            length = have
            try? FileManager.default.removeItem(at: file)
            // The open file stays readable under its new name.
            if (try? FileManager.default.moveItem(at: part, to: file)) != nil {
                let onSaved = onSaved
                Task { @MainActor in onSaved() }
            }
        } else {
            try? FileManager.default.removeItem(at: part)
        }
        serve()
    }

    // MARK: - To the player

    private func serve() {
        pending.removeAll { request in
            if let failure {
                request.finishLoading(with: failure)
                return true
            }
            guard fill(request) else { return false }
            request.finishLoading()
            return true
        }
    }

    /// True when the request has all it asked for.
    private func fill(_ request: AVAssetResourceLoadingRequest) -> Bool {
        guard let length else { return false }
        if let info = request.contentInformationRequest {
            let said = serverMime.flatMap { $0.hasPrefix("video/") ? $0 : nil } ?? mime
            info.contentType = (UTType(mimeType: said).flatMap { $0.conforms(to: .audiovisualContent) ? $0 : nil } ?? .mpeg4Movie).identifier
            info.contentLength = Int64(length)
            info.isByteRangeAccessSupported = true
        }
        guard let data = request.dataRequest else { return true }
        let end = data.requestsAllDataToEndOfResource ? length : min(length, Int(data.requestedOffset) + data.requestedLength)
        while Int(data.currentOffset) < min(end, have) {
            let from = Int(data.currentOffset)
            guard (try? handle.seek(toOffset: UInt64(from))) != nil,
                  let bytes = try? handle.read(upToCount: min(Self.chunk, min(end, have) - from)), !bytes.isEmpty else { return false }
            data.respond(with: bytes)
        }
        if let endOfFile, let endStart, Int(data.currentOffset) >= endStart, Int(data.currentOffset) < end {
            data.respond(with: endOfFile[Int(data.currentOffset) - endStart..<end - endStart])
        }
        return Int(data.currentOffset) >= end
    }
}

nonisolated extension BiteDownload: AVAssetResourceLoaderDelegate {
    func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader, shouldWaitForLoadingOfRequestedResource loadingRequest: AVAssetResourceLoadingRequest
    ) -> Bool {
        pending.append(loadingRequest)
        serve()
        return true
    }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader, didCancel loadingRequest: AVAssetResourceLoadingRequest) {
        pending.removeAll { $0 === loadingRequest }
    }
}

nonisolated extension BiteDownload: URLSessionDataDelegate {
    func urlSession(
        _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        guard let answer = response as? HTTPURLResponse else { return completionHandler(.cancel) }
        if dataTask === endTask {
            endRefused = !isOurEnd(answer)
            return completionHandler(endRefused ? .cancel : .allow)
        }
        switch answer.statusCode {
        case 200:
            // The whole file again: it changed, or this server can't go on from the middle.
            if have > 0 {
                let new = answer.value(forHTTPHeaderField: "ETag")
                // What has been played already can't change under the player.
                guard new == tag, answer.expectedContentLength == Int64(length ?? -1) else {
                    completionHandler(.cancel)
                    return end(URLError(.badServerResponse))
                }
                have = 0
            }
        case 206 where have > 0 && Self.start(of: answer) == have:
            return completionHandler(.allow)
        case 500...599 where have > 0:
            // It was fine a moment ago: try again.
            return completionHandler(.cancel)
        default:
            completionHandler(.cancel)
            return end(URLError(.badServerResponse))
        }
        guard answer.expectedContentLength <= Int64(limit) else {
            completionHandler(.cancel)
            return end(URLError(.dataLengthExceedsMaximum))
        }
        tag = answer.value(forHTTPHeaderField: "ETag")
        serverMime = answer.mimeType?.lowercased()
        length = answer.expectedContentLength > 0 ? Int(answer.expectedContentLength) : nil
        completionHandler(.allow)
        serve()
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard !ended else { return }
        arrived += data.count
        if dataTask === endTask {
            endSoFar.append(data)
            if endSoFar.count > (length ?? 0) - (endStart ?? 0) {
                endRefused = true
                dataTask.cancel()
            }
            return
        }
        guard have + data.count <= limit else { return end(URLError(.dataLengthExceedsMaximum)) }
        do {
            try handle.seek(toOffset: UInt64(have))
            try write(handle, data)
        } catch {
            phoneIsFull = true
            return end(error)
        }
        have += data.count
        lookForIndex()
        serve()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard !ended else { return }
        if task === endTask { return endCompleted(error) }
        if error == nil, length == nil || have == length {
            guard have > 0 else { return end(URLError(.zeroByteResource)) }
            return end(endStillFits ? nil : URLError(.badServerResponse))
        }
        // Nothing arrived yet: the address may be wrong, so the next one gets its turn.
        if have == 0, let error { return end(error) }
        queue.asyncAfter(deadline: .now() + retryAfter) { self.start() }
    }

    /// `bytes 100-199/200`
    private static func start(of answer: HTTPURLResponse) -> Int? {
        answer.value(forHTTPHeaderField: "Content-Range")?.split(separator: " ").last?.split(separator: "-").first.flatMap { Int($0) }
    }
}
