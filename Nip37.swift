import Foundation

/// NIP-37: encrypted, addressable drafts.
/// Spec: https://github.com/nostr-protocol/nips/blob/master/37.md
///
/// A draft is a kind-31234 wrapper event whose `content` is a NIP-44
/// self-encryption (recipient = author) of a stringified inner event:
/// `{ kind, pubkey, created_at, tags, content }`. The wrapper carries
/// `["d", <uuid>]` (addressable identifier) and `["k", <innerKind>]`.
/// An empty-content wrapper with the same `d` tag means "deleted".
nonisolated enum Nip37 {

    static let kindDraft: Int = 31234
    /// In a draft's encrypted part only: the reply was set to private. Never published.
    static let privateReplyTag = "private-reply"

    struct Draft: Identifiable {
        let dTag: String          // UUID (addressable identifier)
        let innerKind: Int        // typically 1
        let content: String       // plaintext (mentions already materialized)
        let tags: [[String]]      // inner tags (e/p/imeta/etc.)
        let createdAt: Int        // the wrapper's created_at (epoch seconds): the version it is
        let wrapperEventId: String
        /// "recipe" or "article", on the wrapper of the website's drafts: both are kind 30023.
        var draftType: String?
        /// Older copies of this same draft under other `d` tags, hidden from the
        /// list. Deleting or posting the draft deletes them too, or the next
        /// one would show up in its place.
        var olderCopies: [Ref] = []
        /// Only on this phone so far (`WaitingDrafts`).
        var isWaiting = false
        /// While it is waiting: the relays' version it was made from, 0 for none.
        var base: Int?

        var id: String { dTag }

        /// What deleting a draft takes.
        struct Ref: Equatable {
            let dTag: String
            var kind = 1
            var createdAt = 0
            var draftType: String?
        }

        var ref: Ref { Ref(dTag: dTag, kind: innerKind, createdAt: createdAt, draftType: draftType) }

        /// First value of the first `name` tag that isn't blank.
        func tagValue(_ name: String) -> String? {
            tags.first { $0.count >= 2 && $0[0] == name && !$0[1].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }?[1]
        }

        /// An article or a recipe (NIP-23): published, or its draft kind.
        var isLongForm: Bool { innerKind == 30023 || innerKind == 30024 }

        /// By tag alone, unlike `RecipeParser.isRecipe`: a recipe still being
        /// written doesn't have every section yet.
        var isRecipe: Bool {
            guard isLongForm else { return false }
            if let draftType { return draftType == "recipe" }
            return tags.contains {
                $0.count >= 2 && $0[0] == "t" && RecipeParser.recipeHashtags.contains($0[1].lowercased())
            }
        }

        /// What a poll offers.
        var pollOptions: [String] {
            tags.filter { $0.count >= 3 && ($0[0] == "option" || $0[0] == "poll_option") }.map { $0[2] }
        }

        /// Nothing to show or save: no text, no attachments, no title on an
        /// article and no options in a poll. Deletes from older versions of this app look like this
        /// once decrypted.
        var isBlank: Bool {
            content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && !tags.contains { $0.first == "imeta" }
                && !(isLongForm && tagValue("title") != nil)
                && !pollOptions.contains { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        }
    }

    /// An empty wrapper means the draft was deleted. Older versions of this app
    /// encrypted an empty note instead: see `Draft.isBlank`.
    static func isDeleted(_ wrapper: NostrEvent) -> Bool {
        wrapper.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// How long relays keep a draft after its last save, the same on the website
    /// and Android. The phone's own copy (`DraftCopies`) doesn't expire.
    static let lifetime = 90 * 86_400

    /// NIP-40.
    static func isExpired(_ wrapper: NostrEvent, now: Int = NostrClock.now()) -> Bool {
        guard let time = wrapper.tags.first(where: { $0.count >= 2 && $0[0] == "expiration" }).flatMap({ Int($0[1]) }) else { return false }
        return time <= now
    }

    /// Two drafts are copies when posting either would give the same post: the
    /// same kind, text and tags. The text alone isn't enough: two photo posts
    /// without captions, or the same answer to two people, are different drafts.
    static func copyKey(_ draft: Draft) -> [String] {
        let tags = draft.tags.filter { $0.first != "client" }.map { tag in
            // When the choice was made isn't part of it.
            if tag.first == DraftFormat.sendTag { return Array(tag.prefix(2) + tag.dropFirst(3)) }
            if tag.first == DraftFormat.sensitiveTag { return Array(tag.prefix(2)) }
            // What follows the id in these is a relay hint, which can change
            // from one save to the next. The marker says reply or root.
            guard let name = tag.first, ["e", "a", "q", "p"].contains(name) else { return tag }
            return Array(tag.prefix(2)) + (name == "e" && tag.count >= 4 ? [tag[3]] : [])
        }
        return [String(draft.innerKind), draft.content.trimmingCharacters(in: .whitespacesAndNewlines)]
            + tags.map { $0.joined(separator: "\u{1F}") }.sorted()
    }

    /// Newest first, with copies folded into the newest of them. Earlier versions
    /// of this app saved a new copy each time a restored composer was closed.
    static func foldCopies(_ drafts: [Draft]) -> [Draft] {
        var out: [Draft] = []
        var index: [[String]: Int] = [:]
        for draft in drafts.sorted(by: { $0.createdAt > $1.createdAt }) {
            let key = copyKey(draft)
            if let known = index[key] {
                out[known].olderCopies.append(draft.ref)
            } else {
                index[key] = out.count
                out.append(draft)
            }
        }
        return out
    }

    static func newDraftId() -> String {
        UUID().uuidString
    }

    /// For a save and for the empty copy that deletes one.
    static func wrapperTags(dTag: String, innerKind: Int, draftType: String? = nil, createdAt: Int) -> [[String]] {
        [["d", dTag], ["k", String(innerKind)]] + (draftType.map { [["draft-type", $0]] } ?? [])
            // From now, if it waited to be signed.
            + [["expiration", String(max(createdAt, NostrClock.now()) + lifetime)]]
    }

    /// Serialize the inner draft payload to JSON. The output is what gets
    /// NIP-44 self-encrypted into the wrapper's `content`. Key order is not
    /// significant — relays only see the encrypted blob.
    static func serializeInner(pubkeyHex: String, innerKind: Int, content: String, tags: [[String]],
                               createdAt: Int = NostrClock.now()) -> String {
        var out = "{\"kind\":"
        out.append(String(innerKind))
        out.append(",\"pubkey\":\"")
        out.append(escape(pubkeyHex))
        out.append("\",\"created_at\":")
        out.append(String(createdAt))
        out.append(",\"tags\":")
        out.append(encodeTags(tags))
        out.append(",\"content\":\"")
        out.append(escape(content))
        out.append("\"}")
        return out
    }

    private static func encodeTags(_ tags: [[String]]) -> String {
        var out = "["
        for (i, tag) in tags.enumerated() {
            if i > 0 { out.append(",") }
            out.append("[")
            for (j, item) in tag.enumerated() {
                if j > 0 { out.append(",") }
                out.append("\"")
                out.append(escape(item))
                out.append("\"")
            }
            out.append("]")
        }
        out.append("]")
        return out
    }

    /// Decode the inner JSON for a wrapper event. Returns nil if the JSON is
    /// malformed or the wrapper is missing its `d` tag.
    static func parseDraft(wrapper: NostrEvent, decryptedJSON: String) -> Draft? {
        guard let data = decryptedJSON.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let dTag = wrapper.tags.first { $0.count >= 2 && $0[0] == "d" }?[1]
        guard let dTag else { return nil }
        // A draft without a kind inside may still name it outside. Taking it for
        // a note would let the composer save an article back as one.
        let wrapperKind = wrapper.tags.first { $0.count >= 2 && $0[0] == "k" }.flatMap { Int($0[1]) }
        let innerKind = (obj["kind"] as? Int) ?? wrapperKind ?? 1
        let content = (obj["content"] as? String) ?? ""
        let rawTags = obj["tags"] as? [[Any]] ?? []
        let tags = rawTags.map { $0.map { "\($0)" } }
        return Draft(
            dTag: dTag,
            innerKind: innerKind,
            content: content,
            tags: tags,
            // Versions are told apart by the wrapper's date. The one inside may be older.
            createdAt: wrapper.createdAt,
            wrapperEventId: wrapper.id,
            draftType: wrapper.tags.first { $0.count >= 2 && $0[0] == "draft-type" }?[1]
        )
    }

    private static func escape(_ s: String) -> String {
        var out = ""
        out.reserveCapacity(s.utf8.count)
        for scalar in s.unicodeScalars {
            switch scalar {
            case "\"": out.append("\\\"")
            case "\\": out.append("\\\\")
            case "\u{08}": out.append("\\b")
            case "\u{0C}": out.append("\\f")
            case "\n": out.append("\\n")
            case "\r": out.append("\\r")
            case "\t": out.append("\\t")
            default:
                if scalar.value < 0x20 {
                    out.append(String(format: "\\u%04x", scalar.value))
                } else {
                    out.unicodeScalars.append(scalar)
                }
            }
        }
        return out
    }
}
