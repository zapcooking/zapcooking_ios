import Foundation

nonisolated enum Nip18 {

    /// Tags for a kind-1 quote-repost referencing another event.
    /// Spec: `["q", id, relayHint, pubkey]` and `["p", pubkey, relayHint?]`
    /// (omitting `p`'s 3rd slot when the hint is empty, and `q`'s 4th slot only
    /// when `event.pubkey` is empty).
    ///
    /// An addressable event (recipe, article) also gets an `a` tag with its
    /// coordinate: the `q` id names one revision, and an edit replaces it, so
    /// the coordinate is what still points at the work afterwards. `q` stays
    /// an event id because the quote consumers (`QuoteGraph`, engagement,
    /// notifications) read it as one.
    static func buildQuoteTags(event: NostrEvent, relayHint: String = "") -> [[String]] {
        let cleanHint = RelayUrlValidator.publicHintOrEmpty(relayHint)
        var qTag: [String] = ["q", event.id, cleanHint]
        if !event.pubkey.isEmpty {
            qTag.append(event.pubkey)
        }
        var pTag: [String] = ["p", event.pubkey]
        if !cleanHint.isEmpty {
            pTag.append(cleanHint)
        }
        var tags: [[String]] = [qTag, pTag]
        if let coordinate = coordinate(of: event) {
            var aTag: [String] = ["a", coordinate]
            if !cleanHint.isEmpty {
                aTag.append(cleanHint)
            }
            tags.append(aTag)
        }
        return tags
    }

    /// Tags for a NIP-18 repost (kind 6 / 16) referencing `event`.
    static func buildRepostTags(
        event: NostrEvent,
        relayHint: String = "",
        includeClientTag: Bool = true
    ) -> [[String]] {
        let cleanHint = RelayUrlValidator.publicHintOrEmpty(relayHint)
        var pTag: [String] = ["p", event.pubkey]
        if !cleanHint.isEmpty {
            pTag.append(cleanHint)
        }
        var tags: [[String]] = [
            ["e", event.id, cleanHint],
            pTag,
            ["k", String(event.kind)]
        ]
        if let coordinate = coordinate(of: event) {
            var aTag: [String] = ["a", coordinate]
            if !cleanHint.isEmpty {
                aTag.append(cleanHint)
            }
            tags.append(aTag)
        }
        if includeClientTag, let clientTag = NostrEvent.clientTagIfEnabled() {
            tags.append(clientTag)
        }
        return tags
    }

    /// The post a repost carries in its content. Nil for anything else, and for a repost that only
    /// names the post in its tags.
    static func repostedEvent(in event: NostrEvent) -> NostrEvent? {
        event.kind == 6 || event.kind == 16 ? NostrEvent.fromJSON(event.content) : nil
    }

    /// NIP-01 addressable range: replaced by `kind:pubkey:d`, so the event id
    /// changes on every edit.
    static func isAddressable(kind: Int) -> Bool { (30000...39999).contains(kind) }

    /// `kind:pubkey:d` for an addressable event; nil for anything else.
    static func coordinate(of event: NostrEvent) -> String? {
        guard isAddressable(kind: event.kind) else { return nil }
        let dTag = event.tags.first(where: { $0.count >= 2 && $0[0] == "d" })?[1] ?? ""
        return "\(event.kind):\(event.pubkey):\(dTag)"
    }

    /// Splits a `kind:pubkey:d` coordinate (the d-tag may itself contain `:`).
    static func parseCoordinate(_ coordinate: String) -> (kind: Int, pubkey: String, dTag: String)? {
        let parts = coordinate.split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false)
        guard parts.count == 3, let kind = Int(parts[0]), isAddressable(kind: kind),
              parts[1].count == 64 else { return nil }
        return (kind, String(parts[1]), String(parts[2]))
    }

    /// Quote URI for `event`: `nostr:naddr…` for an addressable event, so the
    /// quote survives the author editing it; `nostr:nevent…` otherwise.
    static func appendQuoteUri(content: String, quoting event: NostrEvent, relayHints: [String] = []) -> String {
        let sanitizedHints = relayHints.compactMap { RelayUrlValidator.sanitizePublicHint($0) }
        if isAddressable(kind: event.kind) {
            let dTag = event.tags.first(where: { $0.count >= 2 && $0[0] == "d" })?[1] ?? ""
            if let naddr = Nip19.naddrEncode(
                kind: event.kind, pubkeyHex: event.pubkey, dTag: dTag, relays: Array(sanitizedHints.prefix(2))
            ) {
                return content.isEmpty ? "nostr:\(naddr)" : "\(content)\nnostr:\(naddr)"
            }
        }
        return appendNoteUri(
            content: content, eventIdHex: event.id, relayHints: sanitizedHints, authorHex: event.pubkey
        )
    }

    /// Append a quote URI (`\nnostr:nevent1...`) to the given content.
    static func appendNoteUri(content: String, eventIdHex: String, relayHints: [String] = [], authorHex: String? = nil) -> String {
        guard let idBytes = Hex.decode(eventIdHex) else { return content }
        let sanitizedHints = relayHints.compactMap { RelayUrlValidator.sanitizePublicHint($0) }
        let authorBytes: [UInt8]?
        if let authorHex, let bytes = Hex.decode(authorHex) {
            authorBytes = Array(bytes)
        } else {
            authorBytes = nil
        }
        guard let nevent = Nip19.neventEncode(eventId32: Array(idBytes), relays: sanitizedHints, author32: authorBytes) else {
            return content
        }
        if content.isEmpty { return "nostr:\(nevent)" }
        return "\(content)\nnostr:\(nevent)"
    }
}
