import Foundation

/// A few plain words from an article or recipe draft, for its row in Drafts.
nonisolated enum DraftExcerpt {
    /// The summary when there is one, else the start of the body without the
    /// markdown marks that would only be noise in a three-line preview.
    static func text(for draft: Nip37.Draft, limit: Int = 200) -> String {
        if let summary = draft.tagValue("summary") {
            return summary.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        var out = draft.content
        for (pattern, replacement) in [
            (#"!\[[^\]]*\]\([^)]*\)"#, ""),               // pictures
            (#"\[([^\]]*)\]\([^)]*\)"#, "$1"),              // links keep their words
            (#"(?m)^\s*(?:#{1,6}|>|[-*+])\s+"#, ""),        // headings, quotes, bullets
            (#"[*`]+"#, ""),                                // bold, italics, code
            (#"\s+"#, " "),
        ] {
            out = out.replacingOccurrences(of: pattern, with: replacement, options: .regularExpression)
        }
        out = out.trimmingCharacters(in: .whitespacesAndNewlines)
        guard out.count > limit else { return out }
        return out.prefix(limit).trimmingCharacters(in: .whitespacesAndNewlines) + "\u{2026}"
    }
}
