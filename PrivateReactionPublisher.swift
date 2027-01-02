import Foundation

/// Build + send a private reaction to a gift-wrapped (private) reply.
/// Like the reply itself, it goes to one other person and to the own inbox. The reply's `p` tags
/// also name people from the public post it answers. They have no part in it and get nothing.
///
/// The rumor carries a `["k", "1"]` tag to distinguish reactions to a
/// kind-1 private reply from DM reactions (which use `["k", "14"]`).
/// `PrivateInteractionRouter` switches on this tag when routing inbound
/// kind-7 rumors.
@MainActor
enum PrivateReactionPublisher {
    enum SendError: Swift.Error {
        /// The other person's relays didn't accept it. The reaction is off the reply again.
        case notDelivered
        /// The member has this reaction on the reply already.
        case alreadyThere
    }

    /// Send a reaction. Inserts an optimistic count entry locally so the
    /// heart fills in on tap, and the existing triple-key dedup in
    /// `EngagementRepository` prevents the self-copy echo from double-counting
    /// when the wrap arrives back via the kind-1059 subscription.
    @discardableResult
    static func react(
        target: NostrEvent,
        keypair: Keypair,
        picked: PickedEmoji,
        logins: RelayLogins = .shared
    ) async throws -> NostrEvent {
        guard let other = await otherPerson(target, for: keypair.pubkey) else { throw SendError.notDelivered }

        // 1. Build rumor with stable tag order. `k=1` distinguishes from DM
        //    reactions (`k=14`). Custom emoji adds NIP-30 tag.
        let rumorCreatedAt = NostrClock.now()
        var tags: [[String]] = []
        tags.append(["e", target.id, "", target.pubkey])
        tags.append(["p", target.pubkey])
        tags.append(["k", "1"])
        var customEmojiUrl: String? = nil
        if case .custom(let shortcode, let url) = picked {
            tags.append(["emoji", shortcode, url])
            customEmojiUrl = url
        }
        let rumor = Nip17.buildRumorRaw(
            senderPubkey: keypair.pubkey,
            kind: Nip17.Kind.reaction,
            tags: tags,
            content: picked.content,
            createdAt: rumorCreatedAt
        )

        // 2. Optimistic local apply BEFORE publish. The triple-key dedup (eventId|reactor|emoji)
        //    in EngagementRepository also handles the own copy coming back.
        let isNew = EngagementRepository.shared.applyOptimisticReaction(
            eventId: target.id,
            pubkey: keypair.pubkey,
            emoji: picked.content,
            customEmojiUrl: customEmojiUrl
        )
        // Not a second time: taking it off when that fails would undo the first one.
        guard isNew else { throw SendError.alreadyThere }

        // 3. The other person's copy. One of their relays must accept it.
        let addresses = await PrivateDelivery.addresses(of: [other])
        var isDelivered = false
        if addresses.relays[other]?.isEmpty != true, let wrap = try? await Nip17.wrapRumorWithSigner(
            keypair: keypair, recipientPubkey: other, rumor: rumor
        ) {
            _ = DmRepository.shared.markGiftWrapSeen(wrap.id)
            isDelivered = await !PrivateDelivery.deliver([other: wrap], to: addresses, from: keypair.pubkey).isEmpty
        }
        guard isDelivered else {
            EngagementRepository.shared.revertOptimisticReaction(
                eventId: target.id, pubkey: keypair.pubkey, emoji: picked.content
            )
            throw SendError.notDelivered
        }
        // So the member can take it back.
        EngagementRepository.shared.updateReactionEventId(
            eventId: target.id, pubkey: keypair.pubkey, emoji: picked.content, reactionEventId: rumor.id
        )
        PrivateInteractionStore.shared.markPrivate(rumor.id, for: keypair.pubkey)

        // 4. Materialize the synthetic kind-7 NostrEvent the router would
        //    produce on echo. EventPersistQueue writes it to disk so cold
        //    starts see the reaction without waiting for the kind-1059
        //    subscription.
        let synthetic = NostrEvent(
            id: rumor.id,
            pubkey: rumor.pubkey,
            kind: Nip17.Kind.reaction,
            createdAt: rumor.createdAt,
            tags: rumor.tags,
            content: rumor.content,
            sig: ""
        )
        await EventPersistQueue.shared.enqueue(synthetic)
        EmojiRepository.shared.recordUse(picked.frequencyKey)

        // 5. The own copy last, for the member's other devices. The reaction counts without it.
        let ownRelays = await PeerRelayResolver.ownMessageRelays(of: keypair.pubkey, isActive: logins.isActive(keypair.pubkey))
        if other != keypair.pubkey, !ownRelays.isEmpty, let own = try? await Nip17.wrapRumorWithSigner(
            keypair: keypair, recipientPubkey: keypair.pubkey, rumor: rumor
        ) {
            _ = DmRepository.shared.markGiftWrapSeen(own.id)
            _ = await PrivateDelivery.send(
                [PrivateDelivery.Copy(recipient: keypair.pubkey, wrap: own, relays: ownRelays)], from: keypair.pubkey
            )
        }
        return synthetic
    }

    /// The author of the reply. On the member's own reply, the person it answered. If that is
    /// the member too, the answered reply went to someone, and so on back. `nil` when a step isn't
    /// certain. `me` only for a reply that went to nobody else: an answer to the own public post.
    static func otherPerson(_ reply: NostrEvent, for me: String) async -> String? {
        var reply = reply, seen: Set<String> = []
        while reply.pubkey == me {
            guard seen.insert(reply.id).inserted, let answered = answeredPost(of: reply) else { return nil }
            guard answered.author == me else { return answered.author }
            guard let post = await EventStore.shared.eventsByIds([answered.id]).first, post.pubkey == me else { return nil }
            guard await PrivateInteractionStore.shared.isPrivate(post.id) else { return me }
            reply = post
        }
        return reply.pubkey
    }

    /// The post a private reply answers, and who wrote it.
    private static func answeredPost(of reply: NostrEvent) -> (id: String, author: String)? {
        let answered: (id: String, author: String)?
        // A comment is saved as kind 1 too, so its tags tell. The author comes with the answered
        // post's id. `p` tags don't say who is who.
        if reply.tags.contains(where: { ["E", "A", "I"].contains($0.first) }) {
            answered = reply.tags.first { $0.count >= 4 && $0[0] == "e" }.map { ($0[1], $0[3]) }
        } else {
            let id = Nip10.replyTarget(of: reply)
            answered = reply.tags.first { $0.count >= 5 && $0[0] == "e" && $0[1] == id }.map { ($0[1], $0[4]) }
        }
        return answered.flatMap { $0.id.isEmpty || $0.author.isEmpty ? nil : $0 }
    }
}
