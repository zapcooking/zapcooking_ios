import Foundation

/// Build + send a reaction to a DM message (kind-14): a kind-7 rumor carrying
/// `["e", targetRumorId]`, `["p", targetAuthor]`, `["k", "14"]`, wrapped in NIP-17
/// gift wraps — one per conversation participant + a self-copy — so everyone on the
/// encrypted thread sees consistent reactions. Mirrors Android
/// `DmConversationViewModel.sendReaction`. Distinct from `PrivateReactionPublisher`
/// (which targets `k=1` private replies to public notes) so the proven public-reply
/// path isn't disturbed.
@MainActor
enum DmReactionPublisher {
    enum SendError: Swift.Error {
        /// Nobody else's relay accepted it. The reaction is off the message again.
        case notDelivered
        /// The member has this reaction on the message already.
        case alreadyThere
    }

    /// React to `message` in the conversation identified by `conversationKey` whose
    /// other participants are `participants` (excluding the local user). Applies the
    /// reaction optimistically to `DmRepository` before publishing, and takes it off again
    /// unless a relay of at least one other person accepts it. One that's there already isn't sent
    /// again: taking it off when that fails would undo the first one.
    @discardableResult
    static func react(
        message: DmMessage,
        participants: [String],
        conversationKey: String,
        keypair: Keypair,
        picked: PickedEmoji,
        logins: RelayLogins = .shared
    ) async throws -> Bool {
        let rumorCreatedAt = NostrClock.now()
        var tags: [[String]] = []
        tags.append(["e", message.rumorId])
        tags.append(["p", message.senderPubkey])
        tags.append(["k", "14"])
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

        // Optimistic local apply — deduped by (author, emoji) in DmRepository, so the
        // self-wrap echo arriving back via the kind-1059 subscription won't double-count.
        let reaction = DmReaction(
            authorPubkey: keypair.pubkey,
            emoji: picked.content,
            timestamp: rumorCreatedAt,
            emojiUrl: customEmojiUrl
        )
        let repo = DmRepository.shared
        guard !repo.hasReaction(conversationKey: conversationKey, targetRumorId: message.rumorId,
                                by: keypair.pubkey, emoji: picked.content) else { throw SendError.alreadyThere }
        let isNew = repo.addReaction(
            conversationKey: conversationKey,
            targetRumorId: message.rumorId,
            reaction: reaction,
            isSaved: false // only once somebody has it, also if the account is switched meanwhile
        )

        // One wrap per person; same rumor → same rumor id on every device.
        let others = participants.filter { $0 != keypair.pubkey }
        let addresses = await PrivateDelivery.addresses(of: others)
        var wraps: [String: NostrEvent] = [:]
        for recipient in others where addresses.relays[recipient]?.isEmpty != true {
            wraps[recipient] = try? await Nip17.wrapRumorWithSigner(
                keypair: keypair, recipientPubkey: recipient, rumor: rumor
            )
        }
        func sendOwnCopy() async -> Bool {
            let relays = await resolveOwnDmRelays(keypair: keypair, logins: logins)
            guard !relays.isEmpty, let own = try? await Nip17.wrapRumorWithSigner(
                keypair: keypair, recipientPubkey: keypair.pubkey, rumor: rumor
            ) else { return false }
            _ = repo.markGiftWrapSeen(own.id)
            return await !PrivateDelivery.send(
                [PrivateDelivery.Copy(recipient: keypair.pubkey, wrap: own, relays: relays)], from: keypair.pubkey
            ).isEmpty
        }
        // A chat with oneself has only the own copy, so there a relay must accept that one.
        let isDelivered = others.isEmpty
            ? await sendOwnCopy()
            : await !PrivateDelivery.deliver(wraps, to: addresses, from: keypair.pubkey).isEmpty
        guard isDelivered else {
            if isNew {
                repo.removeReaction(conversationKey: conversationKey, targetRumorId: message.rumorId,
                                    by: keypair.pubkey, emoji: picked.content)
            }
            throw SendError.notDelivered
        }
        repo.saveReactions(conversationKey: conversationKey, targetRumorId: message.rumorId)

        // The own copy last: only this account can read it, so it proves nothing about the others.
        if !others.isEmpty { _ = await sendOwnCopy() }

        EmojiRepository.shared.recordUse(picked.frequencyKey)
        return true
    }

    /// Own DM relays for the self-copy: kind-10050 if present, else NIP-65 write relays
    /// (matches the lenient fallback the DM send path uses so reactions work for users
    /// without an explicit kind-10050 list).
    private static func resolveOwnDmRelays(keypair: Keypair, logins: RelayLogins) async -> [String] {
        let dm = await PeerRelayResolver.ownMessageRelays(of: keypair.pubkey, isActive: logins.isActive(keypair.pubkey))
        if !dm.isEmpty { return dm }
        return await RelayListRepository.shared.getWriteRelays(keypair.pubkey)
    }
}
