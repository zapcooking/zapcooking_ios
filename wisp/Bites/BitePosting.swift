import Observation
import UIKit

/// Posts a Bite while its cook does something else in the app, and says where it is. What can go
/// wrong and be tried again is in `BitePost`.
///
/// Nothing is ever posted without a tap: once it has failed or was stopped, it waits. That's also so
/// when the phone gives the app no more time in the background. The draft and
/// the shots stay until a relay has the Bite.
@Observable
@MainActor
final class BitePosting {
    /// One for the app, so that it outlives the screen it was started from.
    static let shared = BitePosting()

    enum Failure: Equatable {
        /// With a problem, another try with the same video fails as well.
        case upload(BiteUpload.Problem?)
        case signing, publishing
    }

    enum Phase {
        case idle
        /// 0 to 1
        case uploading(Double)
        case publishing
        case live(NostrEvent, everywhere: Bool)
        case failed(Failure)
    }

    typealias Make = @MainActor (_ by: Keypair, _ file: URL?, _ onProgress: @escaping @Sendable (Double) -> Void) -> BitePost

    /// Asks the phone to go on for a moment when the app leaves the screen. Calls `ranOut` when
    /// that's over, and returns what to call when it isn't needed anymore.
    typealias Time = @MainActor (_ ranOut: @escaping @MainActor () -> Void) -> @MainActor () -> Void

    private(set) var phase = Phase.idle
    /// One at a time.
    var isBusy: Bool {
        switch phase {
        case .uploading, .publishing: true
        case .idle, .live, .failed: false
        }
    }

    private struct Job {
        let id = UUID()
        let keypair: Keypair
        let file: URL?
        let folder: URL
        var draft: BiteDraft
        /// The phone stopped it.
        var ranOut = false
    }

    @ObservationIgnored private let make: Make
    @ObservationIgnored private let folder: (String) -> URL
    @ObservationIgnored private let time: Time
    /// What's being posted, or can be tried again. A result for any other job is ignored.
    @ObservationIgnored private var job: Job?
    @ObservationIgnored private var work: Task<Void, Never>?

    init(
        make: @escaping Make = { BitePost(by: $0, file: $1, onProgress: $2) },
        folder: @escaping (String) -> URL = { BiteShots.folder(for: $0) },
        time: @escaping Time = { BiteTime($0).end }
    ) {
        self.make = make
        self.folder = folder
        self.time = time
    }

    /// `file`: the finished clip, only needed while the draft has no uploaded video. False when
    /// the one before is still being posted.
    @discardableResult
    func start(_ draft: BiteDraft, file: URL?, by keypair: Keypair) -> Bool {
        guard !isBusy, Signer.canSign(keypair) else { return false }
        let new = Job(keypair: keypair, file: file, folder: folder(keypair.pubkey), draft: draft)
        job = new
        phase = draft.video == nil ? .uploading(0) : .publishing
        try? draft.save(in: new.folder)

        let id = new.id
        var post = make(keypair, file) { [weak self] part in Task { @MainActor [weak self] in self?.uploaded(part, id) } }
        post.save = { [weak self] in self?.keep($0, id) }
        post.onPublishing = { [weak self] in if self?.job?.id == id { self?.phase = .publishing } }
        let (ready, before) = (post, work)
        let end = time { [weak self] in self?.timeRanOut(id) }
        work = Task { [weak self] in
            // One that was stopped may still be winding down.
            await before?.value
            // Stops at once when it was cancelled meanwhile.
            let outcome = await ready.post(draft)
            end()
            self?.finish(outcome, new)
        }
        return true
    }

    func tryAgain() {
        guard case .failed = phase, let job else { return }
        start(job.draft, file: job.file, by: job.keypair)
    }

    /// Stops it and keeps the draft. Too late once it's being published.
    func cancel() {
        if case .uploading = phase { stop() }
    }

    /// The draft is being opened, or the strip was closed. Not while it's posting.
    func release() {
        if !isBusy { stop() }
    }

    /// One that was sent before turned out to be live.
    func showLive(_ event: NostrEvent, everywhere: Bool) {
        if !isBusy { phase = .live(event, everywhere: everywhere) }
    }

    /// Someone else's Bite is never sent on, or shown.
    func accountChanged(to pubkey: String?) {
        let owner: String? = if case .live(let event, _) = phase { event.pubkey } else { job?.keypair.pubkey }
        if let owner, owner != pubkey { stop() }
    }

    /// `request` took down these clips. Nothing here may send one again, or say that it's live.
    func deleted(_ request: NostrEvent) {
        let gone = Set(request.tags.filter { $0.first == "a" && $0.count > 1 }.map { $0[1] })
        func isGone(_ d: String) -> Bool { gone.contains("\(BiteRules.kind):\(request.pubkey):\(d)") }

        if case .live(let event, _) = phase, event.pubkey == request.pubkey, isGone(BiteRules.dTag(of: event)) { phase = .idle }
        let folder = self.folder(request.pubkey)
        let held = job.flatMap { $0.keypair.pubkey == request.pubkey ? $0.draft : nil }
        guard let draft = held ?? BiteDraft.load(from: folder), isGone(draft.d) else { return }
        if held != nil { stop() }
        if let next = draft.afterDeletion(by: request.pubkey) { try? next.save(in: folder) } else { try? BiteShots.empty(folder) }
    }

    /// The work goes on when the app comes back, however much later. So it's cancelled now, and then
    /// only finds out whether an event that was already sent has arrived.
    private func timeRanOut(_ id: UUID) {
        guard job?.id == id, isBusy else { return }
        job?.ranOut = true
        work?.cancel()
    }

    private func stop() {
        work?.cancel()
        job = nil
        phase = .idle
    }

    private func uploaded(_ part: Double, _ id: UUID) {
        // It can arrive after the upload is done.
        guard job?.id == id, case .uploading(let before) = phase, Int(before * 100) != Int(part * 100) else { return }
        phase = .uploading(part)
    }

    private func keep(_ draft: BiteDraft, _ id: UUID) {
        guard job?.id == id, let folder = job?.folder else { return }
        job?.draft = draft
        try? draft.save(in: folder)
    }

    private func finish(_ outcome: BitePost.Outcome, _ done: Job) {
        let isCurrent = job?.id == done.id
        switch outcome {
        case .live(let event, let everywhere):
            // Also when it was stopped just too late: what's kept would be posted again. Unless the
            // folder has another draft by now, or this one was changed.
            let kept = BiteDraft.load(from: done.folder)
            let isSame = kept.map { $0.signed?.id == event.id && BiteTemplate.isUpToDate($0, by: event.pubkey) } ?? false
            if isCurrent || isSame { try? BiteShots.empty(done.folder) }
            guard isCurrent else { return }
            job = nil
            phase = .live(event, everywhere: everywhere)
        case .notUploaded(let problem): if isCurrent { phase = .failed(.upload(problem)) }
        case .notSigned: if isCurrent { phase = .failed(.signing) }
        case .notPublished: if isCurrent { phase = .failed(.publishing) }
        case .stopped:
            guard isCurrent else { return }
            // Back from the background: say how far it came, and wait for a tap.
            if job?.ranOut == true { phase = .failed(job?.draft.video == nil ? .upload(nil) : .publishing) } else { stop() }
        }
    }
}

/// The system's side of `BitePosting.Time`.
@MainActor
private final class BiteTime {
    private var id = UIBackgroundTaskIdentifier.invalid

    init(_ ranOut: @escaping @MainActor () -> Void) {
        // Keeps this until it's ended.
        id = UIApplication.shared.beginBackgroundTask(withName: "Post Bite") {
            ranOut()
            self.end()
        }
    }

    func end() {
        guard id != .invalid else { return }
        UIApplication.shared.endBackgroundTask(id)
        id = .invalid
    }
}
