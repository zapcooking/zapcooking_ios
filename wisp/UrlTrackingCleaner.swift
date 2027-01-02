import Foundation

/// A URL found in composer text that carries tracking query parameters, paired
/// with its cleaned counterpart.
nonisolated struct TrackedUrlMatch: Equatable, Hashable {
    let raw: String
    let clean: String
}

/// Detects and strips tracking query parameters from `http://` / `https://`
/// URLs, mirroring Sidecar's `composer-core.js` (including dmnyc/sidecar#844
/// and dmnyc/zapcooking#15).
///
/// Design contract:
/// - **Offered, never done automatically**: pasting, restoring a draft, or
///   publishing never rewrites URLs behind the user's back. Only an explicit
///   tap on the composer's offer button invokes `cleanAllTrackedUrls(in:)`.
/// - **Textual query-segment removal only**: rebuilding through `URL` or
///   `URLComponents` would re-encode kept parameters (`%20` → `+`, brackets,
///   reordering). Instead we slice the raw query on `&` and keep every
///   non-tracking segment byte-for-byte, preserving scheme/host/port/path,
///   parameter order, encoding, and `#fragment`.
/// - **Deliberate denylist**: never strip the entire query or touch path
///   segments. Amazon's `tag` affiliate code is deliberately omitted so
///   removing "tracking" never quietly strips someone's earnings.
nonisolated enum UrlTrackingCleaner {

    // MARK: - Denylists (shared with Sidecar composer-core.js)

    /// Global tracking parameter names (lowercase exact match).
    private static let trackingParams: Set<String> = [
        // ad-click IDs
        "fbclid", "gclid", "dclid", "gbraid", "wbraid", "msclkid", "twclid", "ttclid",
        "yclid", "igshid", "li_fat_id", "epik", "rdt_cid", "sccid", "srsltid", "s_kwcid",
        // email + marketing platforms
        "mc_cid", "mc_eid", "mkt_tok", "_hsenc", "_hsmi", "vero_conv", "vero_id",
        "oly_anon_id", "oly_enc_id", "__s",
        // analytics and referrer echoes
        "_ga", "_openstat", "ref_src", "ref_url", "ncid", "spm", "at_medium", "at_campaign",
        // Yahoo consent-redirect residue
        "guccounter", "guce_referrer", "guce_referrer_sig",
        // Facebook share callbacks
        "fb_action_ids", "fb_action_types", "fb_ref", "fb_source",
        "action_object_map", "action_type_map", "action_ref_map",
    ]

    /// Analytics parameter namespaces matched by lowercase prefix.
    private static let trackingPrefixes: [String] = [
        "utm_", "pk_", "piwik_", "mtm_", "hsa_",
    ]

    /// Host-scoped tracking parameters: short or generic names that are pure
    /// tracking on a specific host but may be load-bearing elsewhere (e.g.
    /// `t=` is a share token on `x.com` and a timestamp on `youtu.be`; `is=`
    /// is YouTube share tracking alongside `si=` but a signed-URL parameter on
    /// Discord CDN).
    ///
    /// Amazon is deliberately absent (`tag` is an affiliate code).
    private static func hostTrackingParams(for hostname: String) -> Set<String>? {
        let host = hostname.lowercased()
        if matchesDomainOrSubdomain(host, "youtube.com") || matchesDomainOrSubdomain(host, "youtu.be") {
            return ["si", "is", "pp", "feature", "kw"]
        }
        if host == "x.com" || host == "twitter.com" {
            return ["s", "t"]
        }
        if matchesDomainOrSubdomain(host, "spotify.com") {
            return ["si", "nd", "nd_lfid"]
        }
        if matchesDomainOrSubdomain(host, "tiktok.com") {
            return ["is_from_webapp", "sender_device", "_r", "_t"]
        }
        if matchesDomainOrSubdomain(host, "reddit.com") {
            return ["share_id", "rdt", "correlation_id", "ref_source", "ref_campaign"]
        }
        if matchesDomainOrSubdomain(host, "linkedin.com") {
            return ["trk", "trackingid"]
        }
        return nil
    }

    private static func matchesDomainOrSubdomain(_ host: String, _ domain: String) -> Bool {
        host == domain || host.hasSuffix("." + domain)
    }

    /// Case-insensitive check against global tracking names and prefixes.
    static func isTrackingParam(_ name: String) -> Bool {
        let lower = name.lowercased()
        if trackingParams.contains(lower) { return true }
        return trackingPrefixes.contains { lower.hasPrefix($0) }
    }

    // MARK: - Single-URL cleaning

    /// Returns a cleaned URL string with tracking query parameters removed, or
    /// `nil` if the input is not a valid `http(s)` URL or has no tracking
    /// parameters to remove.
    static func cleanTrackedUrl(_ raw: String) -> String? {
        guard hasHttpScheme(raw),
              let qIndex = raw.firstIndex(of: "?") else {
            return nil
        }

        // If `#` comes before `?`, the `?` lives inside the fragment rather
        // than a query string — leave it untouched.
        let firstHash = raw.firstIndex(of: "#")
        if let firstHash, firstHash < qIndex {
            return nil
        }

        let head = raw[..<qIndex]
        guard let hostname = extractHostname(fromHead: String(head)),
              !hostname.isEmpty else {
            return nil
        }

        let tail: Substring
        let query: Substring
        let afterQ = raw.index(after: qIndex)
        if let hashIndex = firstHash {
            tail = raw[hashIndex...]
            query = raw[afterQ..<hashIndex]
        } else {
            tail = ""
            query = raw[afterQ...]
        }

        let hostParams = hostTrackingParams(for: hostname)
        let parts = query.split(separator: "&", omittingEmptySubsequences: true)
        guard !parts.isEmpty else { return nil }

        let kept = parts.filter { part in
            let rawKey: Substring
            if let eq = part.firstIndex(of: "=") {
                rawKey = part[..<eq]
            } else {
                rawKey = part
            }
            let encoded = String(rawKey).replacingOccurrences(of: "+", with: " ")
            let decoded = encoded.removingPercentEncoding ?? encoded
            let lower = decoded.lowercased()
            if isTrackingParam(lower) { return false }
            if let hostParams, hostParams.contains(lower) { return false }
            return true
        }

        guard kept.count < parts.count else { return nil }
        let rebuiltQuery = kept.isEmpty ? "" : "?" + kept.joined(separator: "&")
        return String(head) + rebuiltQuery + String(tail)
    }

    private static func hasHttpScheme(_ s: String) -> Bool {
        let lowerPrefix = s.prefix(8).lowercased()
        return lowerPrefix.hasPrefix("https://") || lowerPrefix.hasPrefix("http://")
    }

    private static func extractHostname(fromHead head: String) -> String? {
        if let host = URLComponents(string: head)?.host, !host.isEmpty {
            return host
        }
        if let host = URL(string: head)?.host, !host.isEmpty {
            return host
        }
        return nil
    }

    // MARK: - Text scanning and replacement

    private static let trailingPunctuation: Set<Character> = [
        ".", ",", ";", ":", "!", "?", "'", "\"",
    ]

    private static let bracketPairs: [(close: Character, open: Character)] = [
        (")", "("),
        ("]", "["),
        ("}", "{"),
    ]

    /// Strips sentence-ending punctuation and unbalanced closing brackets from
    /// a matched URL token while preserving balanced brackets (e.g. Wikipedia
    /// `Foo_(bar)`).
    static func trimUrlTail(_ url: String) -> String {
        var out = url
        while true {
            let before = out
            while let last = out.last, trailingPunctuation.contains(last) {
                out.removeLast()
            }
            for pair in bracketPairs {
                guard out.last == pair.close else { continue }
                let closeCount = out.reduce(0) { $0 + ($1 == pair.close ? 1 : 0) }
                let openCount = out.reduce(0) { $0 + ($1 == pair.open ? 1 : 0) }
                if closeCount > openCount {
                    out.removeLast()
                }
            }
            if out == before { return out }
        }
    }

    private static let urlRegex = try! NSRegularExpression(
        pattern: #"https?://[^\s<>"'`]+"#,
        options: [.caseInsensitive]
    )

    /// Finds every unique tracked URL in `text`, sorted longest-`raw` first so
    /// replacing one link cannot corrupt a longer link that shares its prefix.
    static func findTrackedUrls(in text: String) -> [TrackedUrlMatch] {
        guard text.contains("?") else { return [] }
        let ns = text as NSString
        let range = NSRange(location: 0, length: ns.length)
        let matches = urlRegex.matches(in: text, range: range)
        guard !matches.isEmpty else { return [] }

        var out: [TrackedUrlMatch] = []
        var seen = Set<String>()
        for match in matches {
            let token = ns.substring(with: match.range)
            let raw = trimUrlTail(token)
            guard !raw.isEmpty, seen.insert(raw).inserted else { continue }
            if let clean = cleanTrackedUrl(raw), clean != raw {
                out.append(TrackedUrlMatch(raw: raw, clean: clean))
            }
        }
        out.sort { $0.raw.count > $1.raw.count }
        return out
    }

    /// Replaces every tracked URL in `text` with its cleaned version (longest
    /// first). Returns `text` unchanged if there are no tracked URLs.
    static func cleanAllTrackedUrls(in text: String) -> String {
        let hits = findTrackedUrls(in: text)
        guard !hits.isEmpty else { return text }
        var out = text
        for hit in hits {
            out = out.replacingOccurrences(of: hit.raw, with: hit.clean)
        }
        return out
    }

    /// Offer button label, matching Sidecar: the count is spoken only when
    /// there is more than one unique tracked link.
    static func offerLabel(count: Int) -> String {
        count == 1
            ? "Remove tracking tags"
            : "Remove tracking tags from \(count) links"
    }
}
