import Foundation

/// Build + send a private reply: kind-1 rumor, also when it answers a comment, wrapped in two kind-1059 gift wraps
/// (one to the parent author, or on the member's own private reply to the person that one went
/// to, and one to self) and routed through both sides'
/// kind-10050 DM relays. No public kind-1 is ever published. The returned
/// synthetic `NostrEvent` carries the rumor id + tags so the caller can use it
/// as the optimistic UI seed.
///
/// Mirrors Android `PrivateReplyPublisher.kt` (PR #540) — same recipient set
/// (parent author + self), same shared rumor id across wraps so the parent's
/// reply can route back to a known event on the sender's device.
@MainActor
enum PrivateReplyPublisher {
    enum SendError: Swift.Error {
        /// It answers a private reply of the member's own, and whom that one went to isn't certain.
        case noCertainRecipient
        /// Recipient has no kind-10050 inbox and no NIP-65 read relays. We
        /// refuse to fall back to public infrastructure — the user opted in
        /// to private, and silently leaking the wrap to a default relay would
        /// violate that expectation.
        case noRecipientRelays
        /// Caller has no kind-10050 DM relays of their own to publish the
        /// self-copy to. The self-copy is what lets the sender's other devices
        /// (or a reinstall) see what they sent privately.
        case noOwnRelays
        /// The account holds no key that can sign.
        case cannotSign
        case wrapFailed(Swift.Error)
        /// None of the recipient's relays confirmed the wrap, or looking them up failed. The self-copy isn't sent then,
        /// so `ownTried` is 0. Carries the relay counts for diagnostic messaging.
        case publishFailed(recipientTried: Int, ownTried: Int)
    }

    /// Send a private reply to `parent`. `extraTags` should include any inline
    /// mentions (`["p", pubkey]`), hashtags, and the client tag — *not* the
    /// canonical NIP-10 e/p reply tags, which this function builds itself.
    /// Returns the synthesized rumor event the caller persists locally.
    @discardableResult
    static func send(
        keypair: Keypair,
        parent: NostrEvent,
        root: NostrEvent? = nil,
        content: String,
        extraTags: [[String]] = [],
        logins: RelayLogins = .shared
    ) async throws -> NostrEvent {
        guard Signer.canSign(keypair) else { throw SendError.cannotSign }

        // 0. Whom it is for: the author of the answered post. The member's own private reply went
        //    to somebody else, and its answer goes to that person too.
        var recipient = parent.pubkey
        // An unsigned one counts too: a public post always has its signature here.
        var isOwnPrivate = recipient == keypair.pubkey && parent.sig.isEmpty
        if recipient == keypair.pubkey, !isOwnPrivate { isOwnPrivate = await PrivateInteractionStore.shared.isPrivate(parent.id) }
        if isOwnPrivate {
            guard let other = await PrivateReactionPublisher.otherPerson(parent, for: keypair.pubkey) else {
                throw SendError.noCertainRecipient
            }
            recipient = other
        }

        // 1. Resolve recipient's relays first — fail fast if there's no path
        //    before we burn CPU on encrypt + PoW. The hierarchy is kind-10050 →
        //    kind-10002 inbox → fail; no fallback to write relays.
        let addresses = await PrivateDelivery.addresses(of: [recipient])
        guard let recipientRelays = addresses.relays[recipient] else {
            throw SendError.publishFailed(recipientTried: 0, ownTried: 0)
        }
        guard !recipientRelays.isEmpty else { throw SendError.noRecipientRelays }

        // 2. Own relays for the self-copy. Prefer kind-10050 (NIP-17 DM relays);
        //    fall back to the user's NIP-65 write relays + top scored relays if
        //    no DM relays are configured. The fallback is a soft privacy
        //    trade-off (anyone subscribed to the user's outbox sees they sent
        //    a kind-1059 event) but matches Android's behavior so first-run
        //    users without an explicit kind-10050 list can still send private
        //    replies. The wrap content is still encrypted; only the existence
        //    of the kind-1059 is visible.
        var ownRelays = await PeerRelayResolver.ownMessageRelays(of: keypair.pubkey, isActive: logins.isActive(keypair.pubkey))
        if ownRelays.isEmpty {
            ownRelays = await RelayListRepository.shared.getWriteRelays(keypair.pubkey)
            if let board = RelayScoreBoard.load(pubkey: keypair.pubkey) {
                for entry in board.scoredRelays.prefix(5) {
                    if !ownRelays.contains(entry.url) { ownRelays.append(entry.url) }
                }
            }
        }
        guard !ownRelays.isEmpty else { throw SendError.noOwnRelays }

        // 3. Pin `created_at` for the rumor so both wraps decrypt to the same
        //    rumor id — the parent author's reply can then e-tag what *we*
        //    have locally, keeping the private chain coherent across devices.
        let rumorCreatedAt = NostrClock.now()

        // 4. Build canonical reply tags with validated public relay hints.
        let hints = await RelayHintResolver.resolveReplyHints(parent: Nip22.asComment(parent) ?? parent, root: root)
        var tags = replyTags(to: parent, root: root, relayHint: hints.parentHint, rootRelayHint: hints.rootHint)
        // Their app only tells them about a reply that names them.
        if !tags.contains(where: { $0.count >= 2 && $0[0] == "p" && $0[1] == recipient }) { tags.append(["p", recipient]) }
        for tag in extraTags {
            if !tags.contains(where: { $0 == tag }) {
                tags.append(tag)
            }
        }

        // 5. Build the shared rumor once. `buildRumorRaw` skips the auto-prepended
        //    `["p", recipientPubkey]` so the tag order is exactly the canonical
        //    reply set — no duplicate p-tags, no per-recipient drift.
        let rumor = Nip17.buildRumorRaw(
            senderPubkey: keypair.pubkey,
            kind: 1,
            tags: tags,
            content: content,
            createdAt: rumorCreatedAt
        )

        // 6. Wrap once per recipient. Same rumor → same rumor id on every
        //    decryption. Each wrap is encrypted with its own ephemeral key
        //    and targets one specific recipient's pubkey on the outer envelope.
        let recipientWrap: NostrEvent
        let selfWrap: NostrEvent
        do {
            recipientWrap = try await Nip17.wrapRumorWithSigner(
                keypair: keypair,
                recipientPubkey: recipient,
                rumor: rumor
            )
            selfWrap = try await Nip17.wrapRumorWithSigner(
                keypair: keypair,
                recipientPubkey: keypair.pubkey,
                rumor: rumor
            )
        } catch {
            throw SendError.wrapFailed(error)
        }

        // 7. The recipient's wrap first: nobody else can read it, so one of the recipient's relays
        //    must accept it. The self-copy goes out only after that (10.), so trying again leaves
        //    no second copy. If only the self-copy fails, the reply is still sent.
        guard await !PrivateDelivery.deliver([recipient: recipientWrap], to: addresses, from: keypair.pubkey).isEmpty else {
            throw SendError.publishFailed(recipientTried: recipientRelays.count, ownTried: 0)
        }

        // 8. Synthesize a NostrEvent for the local UI. Sig is empty — this is
        //    a rumor, not a signed event. The id matches what every recipient
        //    sees on decrypt.
        let synthetic = NostrEvent(
            id: rumor.id,
            pubkey: rumor.pubkey,
            kind: 1,
            createdAt: rumor.createdAt,
            tags: rumor.tags,
            content: rumor.content,
            sig: ""
        )

        // 9. Mark private + persist + broadcast for any open thread observers.
        //    Order: mark first so EventStore.seedCache excludes the synthetic on
        //    a concurrent feed refresh.
        PrivateInteractionStore.shared.markPrivate(rumor.id, for: keypair.pubkey)
        await EventPersistQueue.shared.enqueue(synthetic)
        await EventPersistQueue.shared.flush()
        // Pre-seed the gift-wrap dedup so the relay echo of our self-wrap (which
        // we'll receive back through MessagesViewModel's kind-1059 subscription)
        // doesn't double-ingest the same rumor. Both wraps go into the dedup —
        // the recipient wrap can echo back too if relays cross-replicate.
        _ = DmRepository.shared.markGiftWrapSeen(recipientWrap.id)
        _ = DmRepository.shared.markGiftWrapSeen(selfWrap.id)
        // Register this rumor id as one of the active user's own events so
        // inbound notification classification (`classifyZap`,
        // `classifyReaction`, `classifyKind1` for reply detection) accepts
        // events whose e-tag points back at it. Private rumors never appear
        // in the relay-query path that normally populates `selfEventIds`
        // (their author/kind/sig signature isn't a real signed kind-1 on
        // any relay), so this is the only way the user ever sees zaps,
        // reactions, or sub-replies on a private reply they sent.
        // Does nothing when the answer is from an account that isn't active.
        NotificationRepository.shared.learnSelfEvent(id: rumor.id, createdAt: rumor.createdAt, owner: keypair.pubkey)
        NotificationCenter.default.post(
            name: .nostrEventPublished,
            object: nil,
            userInfo: ["event": synthetic, "isPrivate": true]
        )

        // 10. The self-copy last. It can take a while, and the reply is already sent and saved, so
        //     closing the app now loses nothing.
        _ = await PrivateDelivery.send(
            [PrivateDelivery.Copy(recipient: keypair.pubkey, wrap: selfWrap, relays: ownRelays)], from: keypair.pubkey
        )

        return synthetic
    }

    /// The tags that say what a private reply answers. It is a note (kind 1), also under a comment:
    /// apps show a private note there, and don't show a private comment.
    static func replyTags(
        to parent: NostrEvent, root: NostrEvent?, relayHint: String = "", rootRelayHint: String? = nil
    ) -> [[String]] {
        if let comment = Nip22.asComment(parent) {
            return Nip22.buildNoteReplyTags(to: comment, relayHint: relayHint, rootRelayHint: rootRelayHint)
        }
        return Nip10.buildReplyTags(replyTo: parent, relayHint: relayHint, root: root, rootRelayHint: rootRelayHint)
    }
}
