import Foundation

/// NIP-10 helpers: parsing reply / root markers and constructing reply tags.
nonisolated enum Nip10 {

    /// Returns the root event id of `event`, or nil if the event has no `e` tags.
    /// Prefers a marked `root` e-tag; falls back to the first e-tag (legacy positional).
    ///
    /// NIP-22 comments override this: their lowercase `e` names the *immediate
    /// parent* (a nested comment's parent is not the root) and the conversation
    /// root lives in uppercase `E`. Reading lowercase first would re-root a
    /// thread opened on a comment at its parent instead of the conversation.
    static func rootId(of event: NostrEvent) -> String? {
        if event.kind == Nip22.kindComment, let commentRoot = Nip22.rootEventId(of: event) {
            return commentRoot
        }
        let eTags = eTagsExcludingMentions(event)
        if let marked = eTags.first(where: { $0.count >= 4 && $0[3] == "root" }) {
            return marked[1]
        }
        return eTags.first?[1]
    }

    /// Returns the id of the event being directly replied to.
    /// Prefers marked `reply`, then marked `root`, then the last e-tag (legacy positional).
    static func replyTarget(of event: NostrEvent) -> String? {
        let eTags = eTagsExcludingMentions(event)
        if let reply = eTags.first(where: { $0.count >= 4 && $0[3] == "reply" }) {
            return reply[1]
        }
        if let root = eTags.first(where: { $0.count >= 4 && $0[3] == "root" }) {
            return root[1]
        }
        return eTags.last?[1]
    }

    /// Validated public `wss://` relay hint from the event's NIP-10 root `e` tag, if any.
    static func rootRelayHint(of event: NostrEvent) -> String? {
        guard let root = existingRootETag(of: event), root.count >= 3 else { return nil }
        return RelayUrlValidator.sanitizePublicHint(root[2])
    }

    /// Author pubkey carried in the 5th slot of the event's NIP-10 root `e` tag, if any.
    static func rootAuthorPubkey(of event: NostrEvent) -> String? {
        guard let root = existingRootETag(of: event),
              root.count >= 5, !root[4].isEmpty else { return nil }
        return root[4]
    }

    /// Build the e/p tag set for a kind:1 reply to `replyTo`.
    /// - If `replyTo` already participates in a thread (has a root marker or an explicit
    ///   distinct `root` event was provided), the new event keeps that root and marks
    ///   `replyTo` as `reply`.
    /// - Otherwise `replyTo` itself becomes the root.
    /// - Relay hints are strictly validated public `wss://` URLs (private relays like
    ///   `wss://pantry.zap.cooking` are rejected). Valid upstream `root[2]` hints are
    ///   preserved before falling back to `rootRelayHint`.
    /// - Emits the 5th-slot author pubkey `["e", id, relay, marker, author]` whenever
    ///   the referenced event's author is known, omitting the 5th slot only when unknown.
    /// - Always re-emits every distinct `p` tag from the parent so the whole chain stays
    ///   notified, plus `replyTo.pubkey` (and `root` author if known).
    static func buildReplyTags(
        replyTo: NostrEvent,
        relayHint: String = "",
        root: NostrEvent? = nil,
        rootRelayHint: String? = nil,
        rootAuthorPubkey: String? = nil
    ) -> [[String]] {
        var tags: [[String]] = []
        let cleanParentHint = RelayUrlValidator.publicHintOrEmpty(relayHint)

        let existingRoot = existingRootETag(of: replyTo)
        let resolvedRootId: String? = {
            if let existingRoot, !existingRoot[1].isEmpty, existingRoot[1] != replyTo.id {
                return existingRoot[1]
            }
            if let root, !root.id.isEmpty, root.id != replyTo.id {
                return root.id
            }
            return nil
        }()

        var resolvedRootAuthor: String? = nil
        if let rootId = resolvedRootId {
            let upstreamHint: String? = {
                guard let existingRoot, existingRoot[1] == rootId, existingRoot.count >= 3 else { return nil }
                return RelayUrlValidator.sanitizePublicHint(existingRoot[2])
            }()
            let cleanRootHint = upstreamHint ?? RelayUrlValidator.publicHintOrEmpty(rootRelayHint)

            resolvedRootAuthor = {
                if let explicit = rootAuthorPubkey, !explicit.isEmpty { return explicit }
                if let root, root.id == rootId, !root.pubkey.isEmpty { return root.pubkey }
                if let existingRoot, existingRoot[1] == rootId, existingRoot.count >= 5, !existingRoot[4].isEmpty {
                    return existingRoot[4]
                }
                return nil
            }()

            var rootTag = ["e", rootId, cleanRootHint, "root"]
            if let author = resolvedRootAuthor {
                rootTag.append(author)
            }
            tags.append(rootTag)

            var replyTag = ["e", replyTo.id, cleanParentHint, "reply"]
            if !replyTo.pubkey.isEmpty {
                replyTag.append(replyTo.pubkey)
            }
            tags.append(replyTag)
        } else {
            var rootTag = ["e", replyTo.id, cleanParentHint, "root"]
            if !replyTo.pubkey.isEmpty {
                rootTag.append(replyTo.pubkey)
            }
            tags.append(rootTag)
        }

        var participants = participantTags(replyingTo: replyTo)
        if let author = resolvedRootAuthor,
           !participants.contains(where: { $0.count >= 2 && $0[0] == "p" && $0[1] == author }) {
            participants.append(["p", author])
        }
        tags.append(contentsOf: participants)

        return tags
    }

    /// The `p` tags a reply to `parent` must carry so the whole thread stays
    /// notified: every distinct `p` tag already on `parent`, in order, followed
    /// by `parent.pubkey` if it isn't already among them.
    ///
    /// This is the carry-forward that keeps a deep chain intact — e.g. with A↔B
    /// and then B replying to B's own note, A's pubkey rides along from the
    /// parent's `p` tags instead of being dropped. Used by both the public
    /// composer path and `buildReplyTags`.
    static func participantTags(replyingTo parent: NostrEvent) -> [[String]] {
        var tags: [[String]] = []
        var seenP = Set<String>()
        for tag in parent.tags where tag.count >= 2 && tag[0] == "p" && !tag[1].isEmpty {
            if seenP.insert(tag[1]).inserted {
                tags.append(["p", tag[1]])
            }
        }
        if !parent.pubkey.isEmpty, seenP.insert(parent.pubkey).inserted {
            tags.append(["p", parent.pubkey])
        }
        return tags
    }

    private static func existingRootETag(of event: NostrEvent) -> [String]? {
        let eTags = eTagsExcludingMentions(event)
        return eTags.first(where: { $0.count >= 4 && $0[3] == "root" }) ?? eTags.first
    }

    private static func eTagsExcludingMentions(_ event: NostrEvent) -> [[String]] {
        event.tags.filter { tag in
            guard tag.count >= 2, tag[0] == "e" else { return false }
            if tag.count >= 4, tag[3] == "mention" { return false }
            return true
        }
    }
}
