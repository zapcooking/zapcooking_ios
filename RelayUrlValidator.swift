import Foundation

/// Structural validation for NIP-65 / NIP-51 relay URLs. Mirrors Android's
/// `RelayConfig.isValidUrl` / `isConnectableUrl` (see
/// `wisp/app/src/main/kotlin/com/wisp/app/relay/RelayConfig.kt`).
///
/// Many users have garbage in their kind:10002 lists (`http://`, `localhost`,
/// raw IPs, `wss://host:port`, `.onion`). Connecting to those wastes sockets
/// and blocks waiting for handshakes that will never complete. Filter early.
nonisolated enum RelayUrlValidator {

    static func isOnion(_ url: String) -> Bool { url.contains(".onion") }

    /// Lowercase host, strip trailing slashes, drop whitespace. Mirrors
    /// `Nip51Lists.normalize` but lives here so non-MainActor callers (the
    /// scoreboard, ingest paths) can reach it without a hop. Returns nil for
    /// URLs that aren't even parseable as `ws(s)://...`.
    static func normalize(_ url: String) -> String? {
        let trimmed = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let parsed = URL(string: trimmed),
              let scheme = parsed.scheme?.lowercased(),
              scheme == "ws" || scheme == "wss",
              let host = parsed.host?.lowercased(),
              !host.isEmpty
        else { return nil }
        var path = parsed.path
        while path.hasSuffix("/") { path.removeLast() }
        var out = "\(scheme)://\(host)"
        if let port = parsed.port { out += ":\(port)" }
        out += path
        if let q = parsed.query, !q.isEmpty { out += "?\(q)" }
        return out
    }

    /// Normalize → validate in one step. Returns the canonical form if the
    /// URL belongs in a relay list, otherwise nil. Use this at every ingest
    /// point so scoreboard / cache keys can never disagree on the same logical relay.
    static func canonicalize(_ url: String) -> String? {
        guard let normalized = normalize(url),
              isValid(normalized) else { return nil }
        return normalized
    }

    /// Can this URL be stored in a relay list at all?
    /// Allows `.onion` (with `ws://` or `wss://`) regardless of Tor state.
    /// Rejects: `localhost`, IP literals, hosts with explicit ports.
    static func isValid(_ url: String) -> Bool {
        if isOnion(url) {
            return url.hasPrefix("wss://") || url.hasPrefix("ws://")
        }
        guard url.hasPrefix("wss://"),
              let parsed = URL(string: url),
              let host = parsed.host?.lowercased(),
              !host.isEmpty,
              parsed.port == nil
        else { return false }
        if host == "localhost" || host.hasSuffix(".localhost") { return false }
        if isIpLiteral(host) { return false }
        // A public relay has a dotted hostname. A single-label host is either a
        // LAN name (already excluded alongside `localhost` / IP literals) or a
        // mangled URL that `URL(string:)` still parses — `wss://https//relay…`
        // yields host `https` with the real relay in the path, and used to
        // pass here and take a slot in a poll's `relay` tags.
        if !host.contains(".") { return false }
        return true
    }

    /// Can we connect to this URL right now? `.onion` is unreachable on iOS
    /// (no Tor integration), so it's valid-to-store but not connectable.
    static func isConnectable(_ url: String) -> Bool {
        guard isValid(url) else { return false }
        if isOnion(url) { return false }
        return true
    }

    /// Canonical hostnames of private / members-only relays (e.g. `pantry.zap.cooking`)
    /// that must never be emitted as public relay hints in Nostr event tags or share URIs.
    static let privateRelayHosts: Set<String> = Set(
        RelayDefaults.members.compactMap { url in
            normalize(url).flatMap { URL(string: $0)?.host?.lowercased() }
        }
    )

    /// Returns true if `url` points at a known private / members-only relay host.
    static func isPrivateRelay(
        _ url: String,
        privateHosts: Set<String> = privateRelayHosts
    ) -> Bool {
        guard let normalized = normalize(url),
              let host = URL(string: normalized)?.host?.lowercased(),
              !host.isEmpty else { return false }
        return privateHosts.contains(host)
    }

    /// Strict validation + normalization for a public `wss://` relay hint suitable
    /// for publishing in Nostr tags (`e`, `p`, `q`, `a`, `E`, `A`) and share URIs.
    ///
    /// Returns the canonical `wss://...` URL, or `nil` when empty, malformed,
    /// non-`wss://`, unconnectable (`.onion`, `localhost`, IP literals, single-label
    /// hosts, explicit ports), containing credentials, using local/internal suffixes,
    /// decommissioned, or matching a private relay host (e.g. `pantry.zap.cooking`).
    static func sanitizePublicHint(
        _ url: String?,
        privateHosts: Set<String> = privateRelayHosts,
        decommissioned: Set<String> = RelayDefaults.decommissioned
    ) -> String? {
        guard let url else { return nil }
        let trimmed = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let rawParsed = URL(string: trimmed),
              rawParsed.user == nil,
              rawParsed.password == nil else { return nil }
        guard let normalized = normalize(trimmed) else { return nil }
        guard normalized.hasPrefix("wss://") else { return nil }
        guard isConnectable(normalized) else { return nil }
        guard let parsed = URL(string: normalized),
              let host = parsed.host?.lowercased(),
              !host.isEmpty else { return nil }
        if host.hasSuffix(".local") || host.hasSuffix(".internal")
            || host.hasSuffix(".lan") || host.hasSuffix(".home.arpa") {
            return nil
        }
        if privateHosts.contains(host) { return nil }
        if RelayDecommission.isDecommissioned(normalized, in: decommissioned) { return nil }
        return normalized
    }

    /// Canonical public `wss://` relay hint, or `""` when invalid, private, or empty.
    static func publicHintOrEmpty(
        _ url: String?,
        privateHosts: Set<String> = privateRelayHosts,
        decommissioned: Set<String> = RelayDefaults.decommissioned
    ) -> String {
        sanitizePublicHint(url, privateHosts: privateHosts, decommissioned: decommissioned) ?? ""
    }

    /// First valid public `wss://` relay hint from an ordered candidate list, or `""`.
    static func firstPublicHint(
        in urls: [String],
        privateHosts: Set<String> = privateRelayHosts,
        decommissioned: Set<String> = RelayDefaults.decommissioned
    ) -> String {
        for url in urls {
            if let clean = sanitizePublicHint(url, privateHosts: privateHosts, decommissioned: decommissioned) {
                return clean
            }
        }
        return ""
    }

    private static func isIpLiteral(_ host: String) -> Bool {
        if host.hasPrefix("[") && host.hasSuffix("]") { return true } // IPv6 bracketed
        let parts = host.split(separator: ".")
        guard parts.count == 4 else { return false }
        for part in parts {
            guard let n = Int(part), n >= 0, n <= 255 else { return false }
        }
        return true
    }
}
