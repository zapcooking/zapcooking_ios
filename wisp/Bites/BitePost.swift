import Foundation

/// Posts a Bite: upload, sign, publish. Each can fail and be tried again without a second post.
///
/// - The draft is saved after every step, so another try goes on from there: an uploaded video
///   isn't uploaded again, and a signed event is sent again as it is.
/// - There's one `d` per draft. A changed draft is signed again with that `d` and a later date, so
///   it replaces the first version instead of joining it.
/// - Before saying that it failed, the relays are asked for the event: one may have taken it
///   without our hearing back.
///
/// Nothing goes through a queue: a Bite that's still waiting isn't live.
struct BitePost {
    enum Outcome {
        /// `everywhere`: all of the relays we publish to have it.
        case live(NostrEvent, everywhere: Bool)
        case notUploaded(BiteUpload.Problem?)
        case notSigned
        case notPublished
        /// Cancelled, or someone else is signed in by now.
        case stopped
    }

    /// What a relay said to the event.
    nonisolated enum Answer: Equatable, Sendable {
        case took, silent
        case refused(String)
    }

    let owner: String
    var upload: () async throws -> BiteDraft.Video
    /// The address of its still, if there is one. The video is safe by then.
    var poster: () async -> String? = { nil }
    var sign: (BiteTemplate) async throws -> NostrEvent
    /// Keeps the draft. Called after every step that changes it.
    var save: (BiteDraft) -> Void = { _ in }
    /// From here on it can't be cancelled.
    var onPublishing: () -> Void = {}
    var send: @Sendable (NostrEvent, String) async -> Answer = { await BitePost.publish($0, to: $1) }
    var ask: BiteAsk = PoolBiteRelays(retry: true).ask
    /// Who is signed in.
    var account: () -> String? = { NostrKey.load()?.pubkey }
    var now: () -> Int = { NostrClock.now() }

    private var isStopped: Bool { Task.isCancelled || account() != owner }

    func post(_ start: BiteDraft) async -> Outcome {
        var draft = start
        guard !isStopped else { return .stopped }
        if draft.video == nil {
            do {
                draft.video = try await upload()
            } catch {
                return isStopped ? .stopped : .notUploaded(error as? BiteUpload.Problem)
            }
            save(draft)
            guard !isStopped else { return .stopped }
            let still = await poster()
            guard !isStopped else { return .stopped }
            if let still {
                draft.video?.poster = still
                save(draft)
            }
        }

        onPublishing()
        // Twice at most: the second time with a new date, when the first was too old.
        for attempt in 0..<2 {
            if attempt > 0 || !BiteTemplate.isUpToDate(draft, by: owner) {
                guard let template = BiteTemplate(draft, now: now()) else { return .notUploaded(nil) }
                guard let signed = try? await sign(template), signed.pubkey == owner else { return isStopped ? .stopped : .notSigned }
                draft.signed = signed
                save(draft)
                // A signer app can take a minute.
                guard !isStopped else { return .stopped }
            }
            guard let event = draft.signed else { return .notSigned }
            let answers = await tell(event)
            var took = answers.filter { $0 == .took }.count
            if took == 0 {
                // Its own task: it's asked also when this one was cancelled. The event may be out.
                took = await Task { [ask] in await Self.count(of: event.id, ask) }.value
            }
            if took > 0 { return .live(event, everywhere: took == BiteDeletion.confirm.count) }
            guard !isStopped else { return .stopped }
            guard answers.contains(where: Self.isTooOld) else { break }
        }
        return .notPublished
    }

    /// How many of the relays we publish to have it.
    nonisolated static func count(of id: String, _ ask: @escaping BiteAsk) async -> Int {
        await BiteDeletion.count { url in await ask(url, [NostrFilter(ids: [id])], 5).events.contains { $0.id == id } }
    }

    private func tell(_ event: NostrEvent) async -> [Answer] {
        let send = self.send
        return await withTaskGroup(of: Answer.self) { group in
            for url in BiteDeletion.confirm { group.addTask { await send(event, url) } }
            return await group.reduce(into: []) { $0.append($1) }
        }
    }

    nonisolated static func isTooOld(_ answer: Answer) -> Bool {
        guard case .refused(let why) = answer else { return false }
        return why.range(of: "too old|too far|created_at|timestamp|in the past|expired", options: [.regularExpression, .caseInsensitive]) != nil
    }

    private nonisolated static func publish(_ event: NostrEvent, to url: String) async -> Answer {
        let why = Refusal()
        let took = await RelayPool.publish(event: event, to: [url], timeout: 10, onRefuse: { why.set($0) })
        return took.isEmpty ? why.text.map(Answer.refused) ?? .silent : .took
    }

    private nonisolated final class Refusal: @unchecked Sendable {
        private let lock = NSLock()
        private var said: String?
        var text: String? { lock.withLock { said } }
        func set(_ text: String) { lock.withLock { said = text } }
    }
}

extension BitePost {
    /// With everything the app has. `file` is only needed while the video isn't uploaded.
    init(by keypair: Keypair, file: URL?, onProgress: @escaping @Sendable (Double) -> Void) {
        self.init(
            owner: keypair.pubkey,
            upload: {
                guard let file else { throw BiteUpload.Problem.missing }
                return try await BiteUpload.upload(file, by: keypair, onProgress: onProgress)
            },
            poster: {
                guard let file else { return nil }
                return await BiteUpload.poster(of: file, by: keypair)
            },
            sign: { try await Signer.sign(keypair: keypair, kind: BiteRules.kind, tags: $0.tags, content: $0.content, createdAt: $0.createdAt) }
        )
    }
}
