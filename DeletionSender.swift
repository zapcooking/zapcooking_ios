import Foundation
import Observation
import SwiftUI

/// Publishes a NIP-09 kind-5 deletion request for an event the active user authored.
///
/// Deletion requests are advisory — relays and other clients MAY honor them but are not
/// required to. Publish goes to both the user's write relays (so anyone pulling their
/// outbox sees the deletion) and any relays we've actually seen the original event on
/// (so those relays can drop their copy).
extension Notification.Name {
    /// Posted by `DeletionTracker` for every deletion request it takes in: the member's own, once
    /// a relay has it, and other people's. Lists drop the posts, see `DeletedPosts`.
    nonisolated static let eventDeletionRecorded = Notification.Name("WispEventDeletionRecorded")
}

/// Tells a list which posts to drop when the app hears of their deletion, for as long as the
/// list keeps this. Only the author's own request counts, also for the post inside a repost.
nonisolated final class DeletedPosts {
    private let observer: NSObjectProtocol

    init(_ drop: @escaping @MainActor @Sendable (_ isDeleted: (NostrEvent) -> Bool) -> Void) {
        observer = NotificationCenter.default.addObserver(forName: .eventDeletionRecorded, object: nil, queue: .main) { note in
            let requests = Self.requests(in: note)
            guard !requests.isEmpty else { return }
            MainActor.assumeIsolated { drop { Self.names($0, in: requests) } }
        }
    }

    /// Who asked, and for which posts.
    static func requests(in note: Notification) -> [String: Set<String>] {
        note.userInfo?["requests"] as? [String: Set<String>] ?? [:]
    }

    /// Whether the author of `event`, or of the post inside it, asked to delete that post.
    static func names(_ event: NostrEvent, in requests: [String: Set<String>]) -> Bool {
        if requests[event.pubkey]?.contains(event.id) == true { return true }
        guard event.kind == 6, let post = RepostedPost.reference(in: event), let author = post.pubkey else { return false }
        return requests[author]?.contains(post.id) == true
    }

    deinit { NotificationCenter.default.removeObserver(observer) }

    /// Whether its author has deleted it, or the post inside it. For every load: a relay or this
    /// phone may still have a copy.
    static func wasDeleted(_ event: NostrEvent) -> Bool { DeletionTracker.shared.isDeleted(event) }
}

@MainActor
@Observable
final class DeletionSender {
    /// Remembers a request that a relay has taken. `DeletionTracker` tells the screens.
    ///
    /// A quoted-note card elsewhere in the app should read "deleted by its author"
    /// immediately, not after some relay happens to answer a kind-5 query.
    static func record(_ deletion: NostrEvent) async {
        DeletionTracker.shared.ingest(deletion)
        await EventPersistQueue.shared.enqueue(deletion)
    }

    static let shared = DeletionSender()

    typealias WriteRelays = @MainActor (_ pubkey: String) async -> [String]
    typealias Ask = @MainActor (_ relays: [String], _ filter: NostrFilter) async -> [NostrEvent]
    typealias Sign = @MainActor (_ by: Keypair, _ tags: [[String]], _ reason: String, _ date: Int) async throws -> NostrEvent
    /// Whether a relay took it.
    typealias Send = @MainActor (_ event: NostrEvent, _ relays: [String]) async -> Bool

    /// What `delete` uses. Replaceable in tests.
    @ObservationIgnored private let writeRelays: WriteRelays
    @ObservationIgnored private let ask: Ask
    @ObservationIgnored private let sign: Sign
    @ObservationIgnored private let send: Send

    init(
        writeRelays: @escaping WriteRelays = { await RelayListRepository.shared.getWriteRelays($0) },
        ask: @escaping Ask = { await RelayPool.query(relays: $0, filter: $1, timeout: 4, waitForAllRelays: true) },
        sign: @escaping Sign = {
            try await Signer.sign(keypair: $0, kind: Nip09.kindDeletion, tags: $1, content: $2, createdAt: $3)
        },
        send: @escaping Send = { await !RelayPool.publish(event: $0, to: $1, timeout: 8).isEmpty }
    ) {
        self.writeRelays = writeRelays
        self.ask = ask
        self.sign = sign
        self.send = send
    }

    enum SendError: Error {
        case missingKey
        case notAuthor
        /// The post's own signature isn't valid.
        case unchecked
        case noRelays
        case publishFailed
    }

    /// A private reply or reaction is deleted on this phone only. A deletion request is public
    /// and would tell everyone the id of something they can't see. `DeletionTracker` keeps it, so
    /// the gift wrap doesn't bring the post back at the next start.
    private func deleteOnThisPhone(_ eventId: String, pubkey: String) async {
        let store = PrivateInteractionStore.shared
        // Keeps the mark, now that the saved post won't show it any more.
        store.markPrivate(eventId, for: pubkey)
        DeletionTracker.shared.deleteOnThisPhone(eventId, by: pubkey)
        await DeletionTracker.shared.save()
        // The post may still be waiting to be saved.
        await EventPersistQueue.shared.flush()
        await EventStore.shared.remove(id: eventId)
    }

    /// Publish a kind-5 referencing `eventId` without requiring a full `NostrEvent` object.
    /// Used by undo flows (reaction undo, repost undo) where we track only the event id.
    func deleteById(_ eventId: String, kind: Int, keypair: Keypair, reason: String = "") async throws {
        if await PrivateInteractionStore.shared.isPrivate(eventId) {
            return await deleteOnThisPhone(eventId, pubkey: keypair.pubkey)
        }

        var tags = Nip09.deletionTagsForEvent(id: eventId, kind: kind)
        if let clientTag = NostrEvent.clientTagIfEnabled() {
            tags.append(clientTag)
        }

        let event: NostrEvent
        do {
            event = try await Signer.sign(
                keypair: keypair,
                kind: Nip09.kindDeletion,
                tags: tags,
                content: reason
            )
        } catch {
            throw SendError.missingKey
        }

        var set = Set<String>()
        let writes = await RelayListRepository.shared.getWriteRelays(keypair.pubkey)
        for r in writes { set.insert(r) }
        for r in NoteSourceTracker.shared.relays(for: eventId) { set.insert(r) }
        if let board = RelayScoreBoard.load(pubkey: keypair.pubkey) {
            for entry in board.scoredRelays.prefix(3) { set.insert(entry.url) }
        }
        if set.isEmpty {
            set = ["wss://relay.primal.net", "wss://nos.lol"]
        }

        let succeeded = await RelayPool.publish(event: event, to: Array(set), timeout: 8)
        if succeeded.isEmpty { throw SendError.publishFailed }
        await Self.record(event)
    }

    /// Publish a kind-5 referencing `targetEvent.id`. The caller MUST verify `targetEvent.pubkey
    /// == keypair.pubkey` at the UI layer; this method also enforces it defensively.
    ///
    /// False when this one is being deleted already. Then this does nothing.
    @discardableResult
    func delete(_ targetEvent: NostrEvent, keypair: Keypair, reason: String = "") async throws -> Bool {
        guard targetEvent.pubkey == keypair.pubkey else { throw SendError.notAuthor }
        // Before the signature check: a private post has no signature, and nothing is sent for it.
        if await PrivateInteractionStore.shared.isPrivate(targetEvent.id) {
            await deleteOnThisPhone(targetEvent.id, pubkey: keypair.pubkey)
            return true
        }
        guard targetEvent.hasValidSignature() else { throw SendError.unchecked }
        guard begin(targetEvent) else { return false }
        defer { end(targetEvent) }

        // Older versions of an edited article would come back when only the newest is named.
        let versions = await self.versions(of: targetEvent)
        var tags = Nip09.deletionTags(for: targetEvent, known: versions)
        if let clientTag = NostrEvent.clientTagIfEnabled() {
            tags.append(clientTag)
        }

        let event: NostrEvent
        do {
            event = try await sign(
                keypair, tags, reason, Nip09.deletionDate(for: targetEvent, known: versions, now: NostrClock.now())
            )
        } catch {
            throw SendError.missingKey
        }

        let targets = await relays(for: [targetEvent] + versions, by: keypair.pubkey)
        guard await send(event, targets) else { throw SendError.publishFailed }
        await Self.record(event)
        return true
    }

    // MARK: - While it goes

    /// By address, so that every card of an edited article counts.
    private var underWay: Set<String> = []

    func isDeleting(_ event: NostrEvent) -> Bool { underWay.contains(Self.key(event)) }
    /// False when it has begun already.
    func begin(_ event: NostrEvent) -> Bool { underWay.insert(Self.key(event)).inserted }
    func end(_ event: NostrEvent) { underWay.remove(Self.key(event)) }

    private static func key(_ event: NostrEvent) -> String { Nip09.address(event) ?? event.id }

    /// The other versions this phone has, and those the relays still have. Empty for an event
    /// that can't be edited.
    private func versions(of event: NostrEvent) async -> [NostrEvent] {
        guard Nip09.address(event) != nil else { return [] }
        let dTag = Nip71.dTag(of: event)
        let saved = await EventStore.shared.loadVersions(kind: event.kind, author: event.pubkey, dTag: dTag)
        let sources = await relays(for: [event] + Nip09.versions(of: event, in: saved), by: event.pubkey)
        let found = await ask(
            Array(Set(sources + RelayDefaults.indexers)),
            NostrFilter(kinds: [event.kind], authors: [event.pubkey], dTags: [dTag])
        )
        return Nip09.versions(of: event, in: saved + found)
    }

    /// The author's own relays, and those we've seen the events on.
    private func relays(for events: [NostrEvent], by pubkey: String) async -> [String] {
        var set = Set(await writeRelays(pubkey))
        for event in events { set.formUnion(NoteSourceTracker.shared.relays(for: event.id)) }
        if let board = RelayScoreBoard.load(pubkey: pubkey) {
            for entry in board.scoredRelays.prefix(3) { set.insert(entry.url) }
        }
        return set.isEmpty ? ["wss://relay.primal.net", "wss://nos.lol"] : Array(set)
    }
}

/// Over a card while its post is being deleted: nothing on it can be tapped.
struct DeletingCover: ViewModifier {
    let event: NostrEvent

    func body(content: Content) -> some View {
        let isDeleting = DeletionSender.shared.isDeleting(event)
        content
            .opacity(isDeleting ? 0.4 : 1)
            .allowsHitTesting(!isDeleting)
            .accessibilityHidden(isDeleting)
            .overlay {
                if isDeleting {
                    // Takes the taps itself: the lists open a post by a tap on the row around the card.
                    ProgressView("Deleting\u{2026}").controlSize(.large)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .contentShape(Rectangle())
                        .onTapGesture {}
                }
            }
    }
}
