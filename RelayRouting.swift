import Foundation

/// Shared helpers for picking which relays to publish to. Centralizes the "top write relays
/// per pubkey" rule and outbox fan-out rules so the composer and ad-hoc senders (reactions,
/// reposts, poll votes) stay in sync.
nonisolated enum RelayRouting {

    /// Maximum distinct `p`/`P`-tagged participants whose NIP-65 inbox relays
    /// we fan out to on a single publish, so mega-threads stay bounded.
    static let maxParticipantInboxes = 10

    /// Maximum read relays taken per tagged participant.
    static let maxReadRelaysPerParticipant = 5

    /// The top 5 scored relays for `pubkey` (from `RelayScoreBoard`), or a small static
    /// fallback list if no scoreboard exists yet.
    static func topWriteRelays(for pubkey: String) -> [String] {
        if let board = RelayScoreBoard.load(pubkey: pubkey) {
            let top = board.scoredRelays.prefix(5).map(\.url)
            if !top.isEmpty { return top }
        }
        return ["wss://relay.primal.net", "wss://nos.lol"]
    }

    /// Distinct valid 64-char hex pubkeys from `p`/`P` tags plus `extraPubkeys`,
    /// excluding `authorPubkey`, preserving order and capped at `limit`.
    static func participantPubkeys(
        fromTags tags: [[String]],
        extraPubkeys: [String] = [],
        excluding authorPubkey: String,
        limit: Int = maxParticipantInboxes
    ) -> [String] {
        guard limit > 0 else { return [] }
        var seen = Set<String>([authorPubkey])
        var out: [String] = []
        func appendIfEligible(_ pubkey: String) {
            guard out.count < limit,
                  RelayHintResolver.isValidHexPubkey(pubkey),
                  seen.insert(pubkey).inserted else { return }
            out.append(pubkey)
        }
        for pk in extraPubkeys { appendIfEligible(pk) }
        for tag in tags where tag.count >= 2 && (tag[0] == "p" || tag[0] == "P") {
            appendIfEligible(tag[1])
        }
        return out
    }

    /// Outbox relay set for publishing a composed note / reply / quote:
    /// sender's own NIP-65 write relays (falling back to `fallbackWriteRelays` when empty)
    /// unioned with every tagged participant's read relays (capped per participant).
    static func composePublishRelays(
        ownWriteRelays: [String],
        fallbackWriteRelays: [String],
        participantReadRelays: [[String]]
    ) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        func appendConnectable(_ urls: some Sequence<String>) {
            for raw in urls {
                guard let clean = RelayUrlValidator.canonicalize(raw),
                      RelayUrlValidator.isConnectable(clean),
                      seen.insert(clean).inserted else { continue }
                out.append(clean)
            }
        }
        let own = ownWriteRelays.compactMap { raw -> String? in
            guard let c = RelayUrlValidator.canonicalize(raw),
                  RelayUrlValidator.isConnectable(c) else { return nil }
            return c
        }
        appendConnectable(own.isEmpty ? fallbackWriteRelays : own)
        for reads in participantReadRelays {
            appendConnectable(reads.prefix(maxReadRelaysPerParticipant))
        }
        if out.isEmpty {
            return ["wss://relay.primal.net", "wss://nos.lol"]
        }
        return out
    }

    /// Outbox relay set for publishing a reaction (kind 7) or repost (kind 6):
    /// target author's read (inbox) relays unioned with the sender's own NIP-65
    /// write relays (falling back to top scoreboard relays when the sender has
    /// no published write list).
    static func interactionPublishRelays(
        ownWriteRelays: [String],
        targetReadRelays: [String],
        scoreboardRelays: [String]
    ) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        func appendConnectable(_ urls: some Sequence<String>) {
            for raw in urls {
                guard let clean = RelayUrlValidator.canonicalize(raw),
                      RelayUrlValidator.isConnectable(clean),
                      seen.insert(clean).inserted else { continue }
                out.append(clean)
            }
        }
        appendConnectable(targetReadRelays.prefix(5))
        let own = ownWriteRelays.compactMap { raw -> String? in
            guard let c = RelayUrlValidator.canonicalize(raw),
                  RelayUrlValidator.isConnectable(c) else { return nil }
            return c
        }
        if own.isEmpty {
            appendConnectable(scoreboardRelays.prefix(3))
        } else {
            appendConnectable(own.prefix(5))
        }
        if out.isEmpty {
            return ["wss://relay.primal.net", "wss://nos.lol"]
        }
        return out
    }
}
