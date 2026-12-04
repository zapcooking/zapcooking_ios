import Foundation

enum Nip53 {
    static let kindLiveActivity = 30311
    static let kindLiveChatMessage = 1311

    struct LiveActivity: Hashable {
        let dTag: String
        let hostPubkey: String
        let streamerPubkey: String?
        let title: String?
        let summary: String?
        let image: String?
        let status: String?
        let streamingUrl: String?
        let participants: [Participant]
        let relayHints: [String]
        let createdAt: Int

        struct Participant: Hashable {
            let pubkey: String
            let role: String?
        }
    }

    static func aTagValue(host: String, dTag: String) -> String {
        "\(kindLiveActivity):\(host):\(dTag)"
    }

    static func getChatActivityRef(_ event: NostrEvent) -> String? {
        guard event.kind == kindLiveChatMessage else { return nil }
        return event.tags.first(where: { $0.count >= 2 && $0[0] == "a" })?[1]
    }

    static func parseLiveActivity(_ event: NostrEvent) -> LiveActivity? {
        guard event.kind == kindLiveActivity else { return nil }
        guard let dTag = event.tags.first(where: { $0.count >= 2 && $0[0] == "d" })?[1] else { return nil }

        func tag(_ name: String) -> String? {
            event.tags.first(where: { $0.count >= 2 && $0[0] == name })?[1]
        }

        var participants: [LiveActivity.Participant] = []
        for t in event.tags where t.count >= 2 && t[0] == "p" {
            var role: String? = nil
            if t.count >= 4 {
                let r = t[3]
                if !r.isEmpty { role = r }
            }
            participants.append(LiveActivity.Participant(pubkey: t[1], role: role))
        }

        let streamerPubkey = participants.first(where: {
            $0.role?.caseInsensitiveCompare("Host") == .orderedSame
        })?.pubkey

        var seenRelays = Set<String>()
        let relayHints = event.tags.compactMap { t -> String? in
            guard t.count >= 2, t[0] == "relay" || t[0] == "r" else { return nil }
            guard let clean = RelayUrlValidator.sanitizePublicHint(t[1]) else { return nil }
            return seenRelays.insert(clean).inserted ? clean : nil
        }

        return LiveActivity(
            dTag: dTag,
            hostPubkey: event.pubkey,
            streamerPubkey: streamerPubkey,
            title: tag("title"),
            summary: tag("summary"),
            image: tag("image"),
            status: tag("status"),
            streamingUrl: tag("streaming"),
            participants: participants,
            relayHints: relayHints,
            createdAt: event.createdAt
        )
    }

    /// Build NIP-53 kind-1311 live chat message tags with validated public `wss://`
    /// stream relay hint and referenced author pubkeys.
    static func buildChatMessageTags(
        aTagValue: String,
        hostPubkey: String,
        streamRelayHint: String? = nil,
        replyTo: (id: String, pubkey: String)? = nil,
        replyRelayHint: String? = nil,
        mentionPubkeys: [String] = [],
        emojiTags: [[String]] = [],
        includeClientTag: Bool = true
    ) -> [[String]] {
        let cleanStreamHint = RelayUrlValidator.publicHintOrEmpty(streamRelayHint)
        var tags: [[String]] = [
            ["a", aTagValue, cleanStreamHint]
        ]
        var seenP = Set<String>()
        if !hostPubkey.isEmpty, seenP.insert(hostPubkey).inserted {
            tags.append(cleanStreamHint.isEmpty ? ["p", hostPubkey] : ["p", hostPubkey, cleanStreamHint])
        }
        if let reply = replyTo {
            let cleanReplyHint = RelayUrlValidator.sanitizePublicHint(replyRelayHint) ?? cleanStreamHint
            var eTag = ["e", reply.id, cleanReplyHint, "reply"]
            if !reply.pubkey.isEmpty {
                eTag.append(reply.pubkey)
            }
            tags.append(eTag)
            if !reply.pubkey.isEmpty, seenP.insert(reply.pubkey).inserted {
                tags.append(cleanReplyHint.isEmpty ? ["p", reply.pubkey] : ["p", reply.pubkey, cleanReplyHint])
            }
        }
        for pubkey in mentionPubkeys where !pubkey.isEmpty && seenP.insert(pubkey).inserted {
            tags.append(["p", pubkey])
        }
        tags.append(contentsOf: emojiTags)
        if includeClientTag, let client = NostrEvent.clientTagIfEnabled() {
            tags.append(client)
        }
        return tags
    }

    /// Build kind-7 reaction tags for a NIP-53 live chat message with validated
    /// stream relay hint and target author pubkey on `e`, `p`, and `a`.
    static func buildChatReactionTags(
        aTagValue: String,
        messageId: String,
        targetPubkey: String,
        streamRelayHint: String? = nil,
        includeClientTag: Bool = true
    ) -> [[String]] {
        let cleanHint = RelayUrlValidator.publicHintOrEmpty(streamRelayHint)
        var eTag = ["e", messageId, cleanHint]
        if !targetPubkey.isEmpty {
            eTag.append(targetPubkey)
        }
        var pTag = ["p", targetPubkey]
        if !cleanHint.isEmpty {
            pTag.append(cleanHint)
        }
        var aTag = ["a", aTagValue]
        if !cleanHint.isEmpty {
            aTag.append(cleanHint)
        }
        var tags: [[String]] = [
            eTag,
            pTag,
            aTag,
            ["k", String(kindLiveChatMessage)]
        ]
        if includeClientTag, let client = NostrEvent.clientTagIfEnabled() {
            tags.append(client)
        }
        return tags
    }
}
