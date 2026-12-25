import Foundation

/// Sends a comment on a recipe. Unlike other posts, the composer stays open until a relay
/// has it: the thread is on screen behind it, so a comment that looks sent has to be there.
@MainActor
final class RecipeCommentSender {
    enum Outcome {
        case sent(NostrEvent)
        /// No relay took it, or it couldn't be signed.
        case notSent
        /// The cook stopped it before anything was signed or sent.
        case stopped
    }

    /// What was typed, ready to sign.
    struct Comment {
        let keypair: Keypair
        let kind: Int
        let tags: [[String]]
        let content: String
        let relays: [String]
        /// Nil: no proof of work.
        let powDifficulty: Int?
    }

    /// Sends it to every relay, and reports each one that took it.
    var publish: (NostrEvent, [String], _ onAccept: @escaping @Sendable (String) -> Void) async -> Void = {
        event, relays, onAccept in
        // One-shot connections: once this returns, nothing is left that could send it later.
        let taken = await RelayPool.publish(
            event: event, to: relays, timeout: RecipeCommentSender.timeout, onAccept: onAccept
        )
        // So a later delete request goes to the same relays.
        for relay in taken { NoteSourceTracker.shared.record(eventId: event.id, relayUrl: relay) }
    }
    var sign: (Comment, _ tags: [[String]], _ createdAt: Int) async throws -> NostrEvent = {
        try await Signer.sign(keypair: $0.keypair, kind: $0.kind, tags: $1, content: $0.content, createdAt: $2)
    }

    static let timeout: TimeInterval = 15

    /// Signed, but no relay has taken it. Sent again as it is, so trying again can't post
    /// the comment twice.
    private var unsent: UnsentRecipeComment?
    private var mining: Task<Nip13.MineResult?, Never>?

    var isMining: Bool { mining != nil }

    /// Stops the proof of work. The comment isn't sent.
    func stopMining() { mining?.cancel() }

    /// `onMining`: how many attempts so far, then nil when it's over.
    func send(_ comment: Comment, onMining: @escaping (Int?) -> Void = { _ in }) async -> Outcome {
        let event: NostrEvent
        if let unsent, unsent.isSame(comment) {
            event = unsent.event
        } else {
            unsent = nil
            var tags = comment.tags
            var createdAt = NostrClock.now()
            if let difficulty = comment.powDifficulty {
                guard let mined = await mine(comment, createdAt, difficulty, onMining) else { return .stopped }
                tags = mined.tags
                createdAt = mined.createdAt
            }
            guard let signed = try? await sign(comment, tags, createdAt) else { return .notSent }
            event = signed
            unsent = UnsentRecipeComment(event: signed, comment: comment)
        }
        guard await isTaken(event, comment.relays) else { return .notSent }
        unsent = nil
        return .sent(event)
    }

    /// True as soon as one relay has it. It keeps going to the others.
    private func isTaken(_ event: NostrEvent, _ relays: [String]) async -> Bool {
        let (accepted, relay) = AsyncStream.makeStream(of: String.self)
        let publish = publish
        Task {
            await publish(event, relays) { relay.yield($0) }
            relay.finish()
        }
        for await _ in accepted { return true }
        return false
    }

    private func mine(
        _ comment: Comment, _ createdAt: Int, _ difficulty: Int, _ onMining: @escaping (Int?) -> Void
    ) async -> Nip13.MineResult? {
        onMining(0)
        let pubkey = comment.keypair.pubkey, kind = comment.kind, tags = comment.tags, content = comment.content
        let progress: @MainActor @Sendable (Int) -> Void = { [weak self] attempts in
            if self?.mining != nil { onMining(attempts) }
        }
        let task = Task.detached(priority: .userInitiated) {
            Nip13.mine(
                pubkey: pubkey, kind: kind, createdAt: createdAt, tags: tags, content: content,
                targetBits: difficulty, onProgress: { attempts in Task { @MainActor in progress(attempts) } }
            )
        }
        mining = task
        let mined = await task.value
        mining = nil
        onMining(nil)
        // It can find one in the same moment the cook stops it.
        return task.isCancelled ? nil : mined
    }
}

/// A signed comment no relay has taken yet.
struct UnsentRecipeComment {
    let event: NostrEvent
    private let tags: [[String]]

    init(event: NostrEvent, comment: RecipeCommentSender.Comment) {
        self.event = event
        tags = Self.said(comment.tags)
    }

    /// Whether these are the same words, from the same person, to the same place.
    func isSame(_ comment: RecipeCommentSender.Comment) -> Bool {
        event.pubkey == comment.keypair.pubkey && event.kind == comment.kind
            && event.content == comment.content && tags == Self.said(comment.tags)
    }

    /// Relay hints can change between two tries.
    private static func said(_ tags: [[String]]) -> [[String]] {
        tags.map { $0.first?.count == 1 ? Array($0.prefix(2)) : $0 }
    }
}
