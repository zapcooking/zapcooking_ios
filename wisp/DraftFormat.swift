import Foundation

/// The shape of a note inside a draft. Web and Android read and write the same
/// one, so a change here has to be made there too.
///
/// It is the note posting would publish, plus a few tags only drafts have. A
/// draft may come from another app, or a newer version of this one: what the
/// composer has no control for is carried along (`carried`), so that saving it
/// here doesn't lose it.
enum DraftFormat {
    static let pollEndsTag = "zc-ends"
    /// Who the note is for: "all", "pantry", or "relays" and their addresses.
    nonisolated static let sendTag = "zapcooking-send"
    nonisolated static let sensitiveTag = "zapcooking-sensitive"

    // MARK: - Words and attachments

    /// The words, and the links of the attachments after them: whole paragraphs
    /// of picture or video links at the end. A link the author wrote anywhere
    /// else stays in the words. Pictures above a quoted note are found too.
    static func split(_ content: String, described: Set<String>) -> (text: String, urls: [String]) {
        func isMedia(_ line: String) -> Bool {
            AttachmentModel.isBareUrlToken(line) && (described.contains(line) || AttachmentModel.isMediaUrl(line))
        }
        func allMedia(_ paragraph: String) -> Bool { paragraph.components(separatedBy: "\n").allSatisfy(isMedia) }

        var paragraphs = content.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: "\n\n")
        var urls: [String] = []
        var quote: String?
        while let last = paragraphs.last {
            if allMedia(last) {
                urls = last.components(separatedBy: "\n") + urls
            } else if quote == nil, quotedNote(last) != nil, let above = paragraphs.dropLast().last, allMedia(above) {
                quote = last
            } else {
                break
            }
            paragraphs.removeLast()
        }
        return ((paragraphs + [quote].compactMap { $0 }).joined(separator: "\n\n"), urls)
    }

    // MARK: - Quotes

    /// What a paragraph that is only a link to a note or article names: an
    /// event id, or an address (`kind:pubkey:d`).
    static func quotedNote(_ paragraph: String) -> String? {
        guard paragraph.hasPrefix("nostr:"), !paragraph.contains(where: \.isWhitespace) else { return nil }
        return reference(paragraph)
    }

    /// Every note and article linked in the text.
    static func quotes(in text: String) -> Set<String> {
        guard let regex = try? NSRegularExpression(pattern: "nostr:(?:note|nevent|naddr)1[023456789acdefghjklmnpqrstuvwxyz]+")
        else { return [] }
        let ns = text as NSString
        return Set(regex.matches(in: text, range: NSRange(location: 0, length: ns.length)).compactMap {
            reference(ns.substring(with: $0.range))
        })
    }

    private static func reference(_ link: String) -> String? {
        switch Nip19.decodeNostrUri(link) {
        case .noteRef(let id, _, _): return id
        case .addressRef(let dTag, _, let author, let kind):
            guard let author, let kind else { return nil }
            return "\(kind):\(author):\(dTag)"
        default: return nil
        }
    }

    /// The link for a `q` tag that has none in the text.
    static func link(forQuote tag: [String]) -> String? {
        guard tag.count >= 2 else { return nil }
        let relays = tag.count >= 3 ? [RelayUrlValidator.sanitizePublicHint(tag[2])].compactMap { $0 } : []
        if let address = Nip18.parseCoordinate(tag[1]) {
            return Nip19.naddrEncode(kind: address.kind, pubkeyHex: address.pubkey, dTag: address.dTag, relays: relays)
                .map { "nostr:\($0)" }
        }
        guard let id = Hex.decode(tag[1]), id.count == 32 else { return nil }
        let author = tag.count >= 4 ? Hex.decode(tag[3]).flatMap { $0.count == 32 ? Array($0) : nil } : nil
        return Nip19.neventEncode(eventId32: Array(id), relays: relays, author32: author).map { "nostr:\($0)" }
    }

    static func paragraphs(_ parts: String...) -> String {
        parts.filter { !$0.isEmpty }.joined(separator: "\n\n")
    }

    // MARK: - When a poll closes

    /// As picked. A length counts from posting, so a draft doesn't hold a date for it.
    enum PollEnds: Equatable {
        case after(seconds: Int), at(Int), never

        var tag: [String] {
            switch self {
            case .after(let seconds): return [pollEndsTag, #"{"kind":"in","secs":\#(seconds)}"#]
            case .at(let time): return [pollEndsTag, #"{"kind":"at","at":\#(time)}"#]
            case .never: return [pollEndsTag, #"{"kind":"none"}"#]
            }
        }

        /// Drafts from other apps have only the published tag.
        init(tags: [[String]]) {
            func value(_ name: String) -> String? { tags.first { $0.count >= 2 && $0[0] == name }?[1] }
            if let json = value(pollEndsTag)?.data(using: .utf8),
               let ends = try? JSONSerialization.jsonObject(with: json) as? [String: Any] {
                switch ends["kind"] as? String {
                case "in": if let seconds = ends["secs"] as? Int, seconds > 0 { self = .after(seconds: seconds); return }
                case "at": if let time = ends["at"] as? Int, time > 0 { self = .at(time); return }
                case "none": self = .never; return
                default: break
                }
            }
            let time = (value("endsAt") ?? value("closed_at")).flatMap(Int.init) ?? 0
            self = time > 0 ? .at(time) : .never
        }
    }

    // MARK: - Who it is for

    /// Why this app must not send the note: it can't yet post to Pantry only,
    /// or to picked relays only. Nil when it is for everyone.
    static func audienceMessage(_ tags: [[String]]) -> String? {
        guard let tag = tags.first(where: { $0.first == sendTag }), tag.count >= 2 else { return nil }
        if tag[1] == "pantry" {
            return "This post is for Pantry only, and it can't be sent that way from here yet. Your draft is safe: post it on zap.cooking."
        }
        if tag[1] == "relays", tag.dropFirst(3).contains(where: { $0.lowercased().hasPrefix("ws") }) {
            return "This post is for certain relays only, and it can't be sent that way from here yet. Your draft is safe: post it on zap.cooking."
        }
        return nil
    }

    // MARK: - Tags the composer doesn't know

    /// Written again from the composer's own state on every save.
    private static let ownTags: Set<String> = ["client", "content-warning", sensitiveTag, Nip37.privateReplyTag]
    private static let pollTags: Set<String> = [
        "option", "polltype", "endsAt", pollEndsTag, "relay",
        "poll_option", "value_minimum", "value_maximum", "consensus_threshold", "closed_at",
    ]

    /// The draft's tags that the composer would not write back: `rebuilt` is
    /// what it writes for the draft just opened.
    static func carried(_ tags: [[String]], rebuilt: [[String]], isPoll: Bool, hashtags: [String]) -> [[String]] {
        tags.filter { tag in
            guard let name = tag.first, !ownTags.contains(name) else { return false }
            // Kept whole, for the details this app doesn't write itself.
            if name == "imeta" { return true }
            if isPoll, pollTags.contains(name) { return false }
            if name == "t", tag.count >= 2, hashtags.contains(tag[1].lowercased()) { return false }
            return !rebuilt.contains { same($0, tag) }
        }
    }

    /// `tags` with the carried ones that still belong to `content`.
    static func adding(_ carried: [[String]], to tags: [[String]], content: String) -> [[String]] {
        let details = Dictionary(carried.compactMap { tag in imetaUrl(tag).map { ($0, tag) } }, uniquingKeysWith: { a, _ in a })
        var out = tags.map { tag -> [String] in
            guard let url = imetaUrl(tag), let kept = details[url] else { return tag }
            let known = Set(tag.map { slot($0) }).union(["url", "m", "dim", "x", "duration", "alt"])
            return tag + kept.dropFirst().filter { !known.contains(slot($0)) }
        }
        let quoted = quotes(in: content)
        for tag in carried {
            if let url = imetaUrl(tag) {
                // Of a link in the words. A removed attachment's goes with it.
                guard content.contains(url), !out.contains(where: { imetaUrl($0) == url }) else { continue }
            } else {
                if tag[0] == "q", tag.count >= 2, !quoted.contains(tag[1]) { continue }
                if tag[0] == "emoji", tag.count >= 2, !content.contains(":\(tag[1]):") { continue }
                guard !out.contains(where: { same($0, tag) }) else { continue }
            }
            out.append(tag)
        }
        return out
    }

    /// Without the tags only drafts have. Those are never published.
    static func published(_ tags: [[String]]) -> [[String]] {
        tags.filter { tag in
            guard let name = tag.first else { return false }
            return !name.hasPrefix("zapcooking-") && !name.hasPrefix("zc-") && name != Nip37.privateReplyTag
        }
    }

    private static func same(_ a: [String], _ b: [String]) -> Bool { a.prefix(2) == b.prefix(2) }

    private static func slot(_ entry: String) -> String { String(entry.prefix { $0 != " " }) }

    private static func imetaUrl(_ tag: [String]) -> String? {
        guard tag.first == "imeta" else { return nil }
        return tag.first { $0.hasPrefix("url ") }.map { String($0.dropFirst(4)) }
    }
}
