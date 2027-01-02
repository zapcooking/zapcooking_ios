import Foundation

/// NIP-22 comments (kind 1111).
///
/// A comment is always scoped to a root — either a nostr event (`E`/`A` tags)
/// or an external identifier (`I` tag, per NIP-73: a URL, podcast GUID,
/// geohash, ISBN…). Uppercase tags name the *root* scope, lowercase name the
/// *immediate parent*, so a top-level comment repeats the same value in both.
///
/// Two jobs. Rendering: recover enough context that a comment on a web page
/// doesn't read as a stray remark with no subject — see `ExternalRef`.
/// Composing: a reply to a comment must itself be a kind 1111 carrying the
/// parent's root scope forward, whether that root is an external identifier
/// or a nostr event — see `buildReplyTags(to:relayHint:)` and
/// `ComposeViewModel`.
nonisolated enum Nip22 {
    static let kindComment = 1111

    /// The external thing a comment is scoped to, when the scope isn't a
    /// nostr event. `kind` is NIP-73's identifier type (`web`, `podcast:item:guid`,
    /// `isbn`, …); `value` is the identifier itself.
    struct ExternalRef: Equatable {
        let value: String
        let kind: String
        /// Optional hint from the tag's third position — for non-URL
        /// identifiers this is where a human-openable page lives (e.g. a
        /// podcast GUID pointing at its episode page).
        let hint: String?

        /// The URL a "view the original" affordance should open, if any.
        /// Prefers the hint, since for non-`web` kinds the value itself isn't
        /// openable (`podcast:item:guid:…` is an identifier, not a link).
        var openableURL: URL? {
            if let hint, let url = URL(string: hint), url.scheme?.hasPrefix("http") == true {
                return url
            }
            guard kind == "web", let url = URL(string: value),
                  url.scheme?.hasPrefix("http") == true else { return nil }
            return url
        }

        /// Host shown as the source label, e.g. "bitcoinmagazine.com".
        var displayHost: String? {
            guard let host = openableURL?.host else { return nil }
            return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
        }
    }

    static func isComment(_ event: NostrEvent) -> Bool { event.kind == kindComment }

    /// The comment's root scope when it's external (an `I` tag), else nil.
    ///
    /// Returns nil for comments rooted on a nostr event — those already render
    /// with their parent inline, so they need no extra treatment.
    static func externalRoot(of event: NostrEvent) -> ExternalRef? {
        guard isComment(event) else { return nil }
        // A comment scoped to a nostr event carries E/A; only treat I as the
        // root when neither is present, matching the spec's "root scope"
        // exclusivity.
        let hasEventRoot = event.tags.contains { $0.first == "E" || $0.first == "A" }
        guard !hasEventRoot else { return nil }
        guard let iTag = event.tags.first(where: { $0.count >= 2 && $0[0] == "I" }) else { return nil }
        let kind = event.tags.first(where: { $0.count >= 2 && $0[0] == "K" })?[1] ?? "web"
        let hint = iTag.count >= 3 && !iTag[2].isEmpty ? iTag[2] : nil
        return ExternalRef(value: iTag[1], kind: kind, hint: hint)
    }

    /// The comment's immediate parent when it's external (a lowercase `i` tag).
    /// Equals the root for a top-level comment; differs when replying to
    /// another comment on the same external item.
    static func externalParent(of event: NostrEvent) -> ExternalRef? {
        guard isComment(event) else { return nil }
        let hasEventParent = event.tags.contains { $0.first == "e" || $0.first == "a" }
        guard !hasEventParent else { return nil }
        guard let iTag = event.tags.first(where: { $0.count >= 2 && $0[0] == "i" }) else { return nil }
        let kind = event.tags.first(where: { $0.count >= 2 && $0[0] == "k" })?[1] ?? "web"
        let hint = iTag.count >= 3 && !iTag[2].isEmpty ? iTag[2] : nil
        return ExternalRef(value: iTag[1], kind: kind, hint: hint)
    }

    // MARK: - Event-rooted comments

    // A comment can be scoped to a nostr event instead of an external
    // identifier, and in the wild that root is very often a plain kind-1
    // note: a thread starts in NIP-10 and a participant's client switches to
    // comments partway down, carrying `E` = the kind-1 root with `K` = "1".
    // Sidecar captured exactly that shape off public relays
    // (dmnyc/sidecar#326). Only the external (`I`) side was read here before,
    // so those comments were invisible to counting and notifications.

    /// The event this comment is rooted on (uppercase `E`), or nil when the
    /// root is external or addressable.
    static func rootEventId(of event: NostrEvent) -> String? {
        tagValue(event, "E")
    }

    /// The addressable coordinate this comment is rooted on (uppercase `A`), if any.
    static func rootAddress(of event: NostrEvent) -> String? {
        tagValue(event, "A")
    }

    /// Validated public `wss://` relay hint carried on the comment's root `E` or `A` tag, if any.
    static func rootRelayHint(of event: NostrEvent) -> String? {
        for name in ["E", "A"] {
            if let tag = event.tags.first(where: { $0.count >= 3 && $0[0] == name }),
               let clean = RelayUrlValidator.sanitizePublicHint(tag[2]) {
                return clean
            }
        }
        return nil
    }

    /// The kind of the root the comment is scoped to (uppercase `K`). A
    /// string on the wire, because an external root names a NIP-73 type
    /// (`web`, `podcast:item:guid`) rather than a number.
    static func rootKindRaw(of event: NostrEvent) -> String? {
        tagValue(event, "K")
    }

    /// Author of the root event (uppercase `P`, falling back to `E[3]` if present).
    static func rootAuthor(of event: NostrEvent) -> String? {
        if let p = tagValue(event, "P") { return p }
        if let e = event.tags.first(where: { $0.count >= 4 && $0[0] == "E" }),
           !e[3].isEmpty {
            return e[3]
        }
        return nil
    }

    /// The comment's immediate parent event (lowercase `e`). Equals the root
    /// for a top-level comment; points at another comment further down.
    static func parentEventId(of event: NostrEvent) -> String? {
        tagValue(event, "e")
    }

    /// The immediate parent's kind (lowercase `k`).
    ///
    /// This is the tag that decides whether someone answered a note or a
    /// comment, which is the distinction Sidecar labels and the reason this
    /// is carried onto the notification row rather than discarded.
    static func parentKindRaw(of event: NostrEvent) -> String? {
        tagValue(event, "k")
    }

    /// The immediate parent's kind as an integer, or nil when the parent is
    /// an external identifier (`k` = "web" and friends).
    static func parentKind(of event: NostrEvent) -> Int? {
        parentKindRaw(of: event).flatMap(Int.init)
    }

    /// Author of the immediate parent (lowercase `p`).
    static func parentAuthor(of event: NostrEvent) -> String? {
        tagValue(event, "p")
    }

    /// First value of the first tag with this exact name. Case matters — `E`
    /// and `e` mean different things in this NIP, so this deliberately does
    /// not fold case.
    private static func tagValue(_ event: NostrEvent, _ name: String) -> String? {
        guard let tag = event.tags.first(where: { $0.count >= 2 && $0[0] == name }),
              !tag[1].isEmpty else { return nil }
        return tag[1]
    }

    /// Build the tag set for a kind-1111 reply to `parent`, carrying its root
    /// scope forward (with validated public `wss://` relay hints on `E`/`A`/`P`
    /// and external `I` tags left untouched) and pointing the lowercase tags
    /// at `parent`.
    ///
    /// Any comment parent qualifies — externally rooted (`I`) or event-rooted
    /// (`E`/`A`). NIP-22 forbids answering a comment with a kind-1: the root
    /// scope has to survive the hop, and a kind-1's NIP-10 `e` tags can neither
    /// express an `I` root nor stay visible to `#E` readers, which is how a
    /// branch silently drops out of every comment-aware client.
    /// Returns nil when `parent` isn't a comment carrying a root scope —
    /// callers fall back to NIP-10 kind-1 threading for plain notes.
    static func buildReplyTags(
        to parent: NostrEvent,
        relayHint: String = "",
        rootRelayHint: String? = nil
    ) -> [[String]]? {
        guard isComment(parent) else { return nil }
        // Copy the root scope, one tag per name: `E`/`A`/`I` name the root,
        // `K` its kind, `P` its author. A parent without any of E/A/I is
        // malformed — the reply would be unscoped and unthreadable, so refuse.
        let rootScopeNames: Set<String> = ["E", "A", "I", "K", "P"]
        var seenNames = Set<String>()
        let rawRootScope = parent.tags.filter { tag in
            guard let name = tag.first, rootScopeNames.contains(name),
                  tag.count >= 2, !tag[1].isEmpty else { return false }
            return seenNames.insert(name).inserted
        }
        guard rawRootScope.contains(where: { $0[0] == "E" || $0[0] == "A" || $0[0] == "I" }) else {
            return nil
        }

        let isExternalRoot = !rawRootScope.contains(where: { $0[0] == "E" || $0[0] == "A" })
        let fallbackRootHint = isExternalRoot ? "" : RelayUrlValidator.publicHintOrEmpty(rootRelayHint)
        let resolvedRootAuthor = rootAuthor(of: parent)

        var tags: [[String]] = rawRootScope.map { tag in
            switch tag[0] {
            case "E":
                let upstreamHint = tag.count >= 3 ? RelayUrlValidator.sanitizePublicHint(tag[2]) : nil
                let hint = upstreamHint ?? fallbackRootHint
                let author = (tag.count >= 4 && !tag[3].isEmpty) ? tag[3] : resolvedRootAuthor
                if let author, !author.isEmpty {
                    return ["E", tag[1], hint, author]
                }
                return hint.isEmpty ? ["E", tag[1]] : ["E", tag[1], hint]
            case "A":
                let upstreamHint = tag.count >= 3 ? RelayUrlValidator.sanitizePublicHint(tag[2]) : nil
                let hint = upstreamHint ?? fallbackRootHint
                return hint.isEmpty ? ["A", tag[1]] : ["A", tag[1], hint]
            case "P":
                let upstreamHint = tag.count >= 3 ? RelayUrlValidator.sanitizePublicHint(tag[2]) : nil
                let hint = upstreamHint ?? fallbackRootHint
                return hint.isEmpty ? ["P", tag[1]] : ["P", tag[1], hint]
            case "I", "K":
                // External root identifier (`I`, including any NIP-73 web URL hint)
                // and kind (`K`) are preserved verbatim.
                return tag
            default:
                return tag
            }
        }

        let cleanParentHint = RelayUrlValidator.publicHintOrEmpty(relayHint)
        // Parent is the comment itself — an event — so the lowercase side uses
        // e/k/p regardless of which form the root scope takes.
        var parentETag = ["e", parent.id, cleanParentHint]
        if !parent.pubkey.isEmpty {
            parentETag.append(parent.pubkey)
        }
        tags.append(parentETag)
        tags.append(["k", String(kindComment)])
        var parentPTag = ["p", parent.pubkey]
        if !cleanParentHint.isEmpty {
            parentPTag.append(cleanParentHint)
        }
        tags.append(parentPTag)
        return tags
    }

    /// `event` as a comment, or nil when it isn't one. Private answers to comments that were sent
    /// before are saved as kind 1, with the tags of a comment.
    static func asComment(_ event: NostrEvent) -> NostrEvent? {
        if isComment(event) { return event }
        guard event.kind == 1, event.sig.isEmpty,
              event.tags.contains(where: { $0.count >= 2 && ["E", "A", "I"].contains($0[0]) }) else { return nil }
        return NostrEvent(id: event.id, pubkey: event.pubkey, kind: kindComment, createdAt: event.createdAt,
                          tags: event.tags, content: event.content, sig: event.sig)
    }

    /// Tags for a note (kind 1) that answers `comment`. Only private answers are notes: a public
    /// answer to a comment is a comment (`buildReplyTags`).
    ///
    /// The conversation starts at the post in the comment's `E`: its lowercase `e` can be another
    /// comment. An article or web page isn't a post a note can name as its start, so the note
    /// names only the comment then.
    static func buildNoteReplyTags(to comment: NostrEvent, relayHint: String = "", rootRelayHint: String? = nil) -> [[String]] {
        func link(_ id: String, _ hint: String, _ marker: String, _ author: String?) -> [String] {
            ["e", id, hint, marker] + (author.map { $0.isEmpty ? [] : [$0] } ?? [])
        }
        let hint = RelayUrlValidator.publicHintOrEmpty(relayHint)
        let person = ["p", comment.pubkey]
        let isUnderPost = tagValue(comment, "A") == nil && tagValue(comment, "I") == nil
        guard isUnderPost, let start = rootEventId(of: comment), start != comment.id else {
            return [link(comment.id, hint, "root", comment.pubkey), person]
        }
        let startHint = self.rootRelayHint(of: comment) ?? RelayUrlValidator.publicHintOrEmpty(rootRelayHint)
        return [link(start, startHint, "root", rootAuthor(of: comment)), link(comment.id, hint, "reply", comment.pubkey), person]
    }

    /// Tags for a comment on `recipe` itself, as the website writes them: the recipe's
    /// address is both root and parent. Nil when it isn't a recipe, so replies to other
    /// posts and articles don't change.
    ///
    /// An unsigned kind 30023 is a recipe too: it stands in for the recipe when a saved
    /// comment is opened again (`ComposeViewModel.loadDraft`).
    static func buildRecipeCommentTags(on recipe: NostrEvent, relayHint: String = "") -> [[String]]? {
        guard recipe.kind == RecipeParser.recipeKind,
              recipe.sig.isEmpty || RecipeParser.isRecipe(recipe),
              let dTag = tagValue(recipe, "d") else { return nil }
        let relay = RelayUrlValidator.sanitizePublicHint(tagValue(recipe, "relay") ?? "")
            ?? RelayUrlValidator.publicHintOrEmpty(relayHint)
        func tag(_ parts: String...) -> [String] { relay.isEmpty ? parts : parts + [relay] }
        let address = "\(recipe.kind):\(recipe.pubkey):\(dTag)"
        let kind = String(recipe.kind)
        return [
            tag("A", address), ["K", kind], tag("P", recipe.pubkey),
            tag("a", address), ["k", kind], tag("p", recipe.pubkey),
            ["e", recipe.id, relay, recipe.pubkey],
        ]
    }

    /// Whether `event` belongs on the thread screen rooted at `targets` — the
    /// thread's root id and/or focal id, plus any NIP-22 comment anchors.
    ///
    /// The two threading systems answer this differently. A kind-1 NIP-10
    /// reply carries the conversation root in a lowercase `e` tag, so a
    /// `#e = root` filter reaches its whole tree. A NIP-22 comment carries
    /// only its *immediate parent* in lowercase `e` and names the root in
    /// uppercase `E` — so a comment-to-comment reply matches no lowercase
    /// check even though it hangs off the same root. Thread display and the
    /// live reply stream must accept both forms.
    static func threadsOffRoot(_ event: NostrEvent, targets: Set<String>) -> Bool {
        var parentEventIds: [String] = []
        var rootEventIds: [String] = []
        for tag in event.tags where tag.count >= 2 {
            switch tag[0] {
            case "e": parentEventIds.append(tag[1])
            case "E": rootEventIds.append(tag[1])
            default: break
            }
        }
        return parentEventIds.contains(where: targets.contains)
            || rootEventIds.contains(where: targets.contains)
    }

    /// True when `event` is a comment whose root scope is a nostr event
    /// (uppercase `E`/`A`) rather than an external identifier (`I`).
    ///
    /// These are the comments that live inside nostr threads — including
    /// mixed threads that began as kind-1 NIP-10 and switched to comments
    /// partway down. Profile surfaces group them with kind-1 replies; the
    /// lowercase `e` can't be the test, because a nested comment on an
    /// external item carries one too (pointing at the parent comment).
    static func isEventRootedComment(_ event: NostrEvent) -> Bool {
        guard isComment(event) else { return false }
        return event.tags.contains { tag in
            tag.count >= 2 && (tag[0] == "E" || tag[0] == "A") && !tag[1].isEmpty
        }
    }

    /// True when `event` is a kind-1 note replying to a kind-1111 comment.
    ///
    /// Comment threads are a 1111-only namespace: a kind 1 whose reply target
    /// is a comment belongs to the main feed, not the comment subtree — thread
    /// and article-comment views hide it and it must not bump the comment's
    /// reply count (the same rule barrydeen/wisp#667 ships on Android).
    /// Detection reads the `k` tag when the replying client emitted one, and
    /// otherwise resolves the reply target's kind through `parentKindOf` (the
    /// caller's in-memory map). An unresolvable parent returns false — an
    /// unknown parent counts as a normal reply rather than a dropped one.
    /// Callers exempt private gift-wrapped replies: private comment publishing
    /// isn't implemented, so a private reply rumor is still kind 1.
    static func isStrayKind1OnComment(_ event: NostrEvent, parentKindOf: (String) -> Int?) -> Bool {
        guard event.kind == 1 else { return false }
        if event.tags.contains(where: { $0.count >= 2 && $0[0] == "k" && Int($0[1]) == kindComment }) {
            return true
        }
        guard let parentId = Nip10.replyTarget(of: event) else { return false }
        return parentKindOf(parentId) == kindComment
    }
}
