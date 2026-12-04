import Foundation

/// Resolves validated public `wss://` relay hints for referenced Nostr events.
///
/// Priority order (matching Sidecar PR #754 / ZapCooking Web PR #1055):
///   1. Referenced author's NIP-65 `write` relay (strict — read-only relays are
///      not used, and private relays such as `wss://pantry.zap.cooking` are excluded).
///   2. Observed / seen-on relays for the referenced event (`NoteSourceTracker`).
///   3. Empty string `""` when no valid public `wss://` relay is available.
///
/// Uncached NIP-65 lookups are bounded by `defaultFetchTimeout` so publishing
/// never stalls on slow indexers.
enum RelayHintResolver {
    /// Maximum wait for an uncached NIP-65 kind-10002 lookup before falling back
    /// to observed relays.
    nonisolated static let defaultFetchTimeout: TimeInterval = 1.5

    /// Pure hint selection: prefer `preferredHint` when valid public `wss://`,
    /// else first valid public `wss://` in `authorWriteRelays`, else first valid
    /// public `wss://` in `observedRelays`, else `""`.
    nonisolated static func selectHint(
        authorWriteRelays: [String],
        observedRelays: [String],
        preferredHint: String? = nil
    ) -> String {
        if let cleanPreferred = RelayUrlValidator.sanitizePublicHint(preferredHint) {
            return cleanPreferred
        }
        let authorHint = RelayUrlValidator.firstPublicHint(in: authorWriteRelays)
        if !authorHint.isEmpty {
            return authorHint
        }
        return RelayUrlValidator.firstPublicHint(in: observedRelays)
    }

    /// Synchronous cache-only hint lookup (no network I/O).
    /// Prefers cached NIP-65 `write` relays for `authorPubkey`, then observed relays
    /// from `NoteSourceTracker`, then optional `fallbackHint` (e.g. from a loaded draft).
    @MainActor
    static func cachedHint(
        forEventId eventId: String,
        authorPubkey: String?,
        fallbackHint: String? = nil
    ) -> String {
        let authorWrites: [String]
        if let authorPubkey, isValidHexPubkey(authorPubkey),
           let cached = RelayListRepository.shared.cachedStrictWriteRelays(authorPubkey) {
            authorWrites = cached
        } else {
            authorWrites = []
        }
        let observed = eventId.isEmpty ? [] : NoteSourceTracker.shared.relays(for: eventId)
        let primary = selectHint(authorWriteRelays: authorWrites, observedRelays: observed)
        if !primary.isEmpty { return primary }
        return RelayUrlValidator.publicHintOrEmpty(fallbackHint)
    }

    /// Async hint lookup: checks cached NIP-65 `write` relays first; on cache miss,
    /// fetches the author's NIP-65 `write` relays with a bounded timeout before
    /// falling back to observed relays from `NoteSourceTracker` (and optional `fallbackHint`).
    @MainActor
    static func resolveHint(
        forEventId eventId: String,
        authorPubkey: String?,
        fallbackHint: String? = nil,
        timeout: TimeInterval = defaultFetchTimeout
    ) async -> String {
        let observed = eventId.isEmpty ? [] : NoteSourceTracker.shared.relays(for: eventId)
        let resolved = await resolveHint(
            authorPubkey: authorPubkey,
            observedRelays: observed,
            timeout: timeout,
            cachedWrites: { pk in
                RelayListRepository.shared.cachedStrictWriteRelays(pk)
            },
            fetchWrites: { pk in
                await RelayListRepository.shared.readWriteSplit(pk).write
            }
        )
        if !resolved.isEmpty { return resolved }
        return RelayUrlValidator.publicHintOrEmpty(fallbackHint)
    }

    /// Convenience for resolving a hint for a full `NostrEvent`.
    @MainActor
    static func resolveHint(
        for event: NostrEvent,
        fallbackHint: String? = nil,
        timeout: TimeInterval = defaultFetchTimeout
    ) async -> String {
        await resolveHint(
            forEventId: event.id,
            authorPubkey: event.pubkey,
            fallbackHint: fallbackHint,
            timeout: timeout
        )
    }

    /// Resolve both parent and (when needed) thread-root hints for a reply to `parent`.
    /// Preserves any valid public `wss://` upstream root hint without extra network work.
    @MainActor
    static func resolveReplyHints(
        parent: NostrEvent,
        root: NostrEvent? = nil,
        fallbackParentHint: String? = nil,
        fallbackRootHint: String? = nil,
        timeout: TimeInterval = defaultFetchTimeout
    ) async -> (parentHint: String, rootHint: String?) {
        async let parentHintTask = resolveHint(
            for: parent,
            fallbackHint: fallbackParentHint,
            timeout: timeout
        )

        let resolvedRootHint: String?
        if Nip22.isComment(parent) {
            if let upstream = Nip22.rootRelayHint(of: parent) {
                resolvedRootHint = upstream
            } else if let rootEventId = Nip22.rootEventId(of: parent) {
                let rootAuthor = Nip22.rootAuthor(of: parent)
                let hint = await resolveHint(
                    forEventId: rootEventId,
                    authorPubkey: rootAuthor,
                    fallbackHint: fallbackRootHint,
                    timeout: timeout
                )
                resolvedRootHint = hint.isEmpty ? nil : hint
            } else if let rootCoord = Nip22.rootAddress(of: parent) {
                let rootAuthor = Nip22.rootAuthor(of: parent) ?? Nip18.parseCoordinate(rootCoord)?.pubkey
                let hint = await resolveHint(
                    forEventId: "",
                    authorPubkey: rootAuthor,
                    fallbackHint: fallbackRootHint,
                    timeout: timeout
                )
                resolvedRootHint = hint.isEmpty ? nil : hint
            } else {
                // External `I` root (web URL / NIP-73) — leave untouched.
                resolvedRootHint = nil
            }
        } else {
            let existingRootId = Nip10.rootId(of: parent)
            let effectiveRootId: String? = {
                if let existingRootId, existingRootId != parent.id { return existingRootId }
                if let root, !root.id.isEmpty, root.id != parent.id { return root.id }
                return nil
            }()
            if let rootId = effectiveRootId {
                if let upstream = Nip10.rootRelayHint(of: parent) {
                    resolvedRootHint = upstream
                } else {
                    let rootAuthor: String? = {
                        if let root, root.id == rootId, !root.pubkey.isEmpty { return root.pubkey }
                        return Nip10.rootAuthorPubkey(of: parent)
                    }()
                    let hint = await resolveHint(
                        forEventId: rootId,
                        authorPubkey: rootAuthor,
                        fallbackHint: fallbackRootHint,
                        timeout: timeout
                    )
                    resolvedRootHint = hint.isEmpty ? nil : hint
                }
            } else {
                resolvedRootHint = nil
            }
        }

        let parentHint = await parentHintTask
        return (parentHint, resolvedRootHint)
    }

    /// Testable core for bounded-timeout NIP-65 write-relay resolution with observed fallback.
    @MainActor
    static func resolveHint(
        authorPubkey: String?,
        observedRelays: [String],
        timeout: TimeInterval = defaultFetchTimeout,
        cachedWrites: (String) -> [String]?,
        fetchWrites: @escaping @Sendable (String) async -> [String]
    ) async -> String {
        if let authorPubkey, isValidHexPubkey(authorPubkey) {
            if let cached = cachedWrites(authorPubkey) {
                return selectHint(authorWriteRelays: cached, observedRelays: observedRelays)
            }
            let fetched = await fetchWithTimeout(seconds: timeout) {
                await fetchWrites(authorPubkey)
            } ?? []
            return selectHint(authorWriteRelays: fetched, observedRelays: observedRelays)
        }
        return selectHint(authorWriteRelays: [], observedRelays: observedRelays)
    }

    /// Returns up to `limit` sanitized public `wss://` relay hints for an event
    /// (e.g. `nevent` / `naddr` URIs), deduplicated in priority order.
    @MainActor
    static func publicHints(
        forEventId eventId: String,
        authorPubkey: String?,
        primaryHint: String? = nil,
        limit: Int = 2
    ) -> [String] {
        guard limit > 0 else { return [] }
        var out: [String] = []
        var seen = Set<String>()
        func appendIfValid(_ raw: String?) {
            guard out.count < limit,
                  let clean = RelayUrlValidator.sanitizePublicHint(raw),
                  seen.insert(clean).inserted else { return }
            out.append(clean)
        }
        appendIfValid(primaryHint)
        if let authorPubkey, isValidHexPubkey(authorPubkey),
           let writes = RelayListRepository.shared.cachedStrictWriteRelays(authorPubkey) {
            for url in writes { appendIfValid(url) }
        }
        if !eventId.isEmpty {
            for url in NoteSourceTracker.shared.relays(for: eventId) { appendIfValid(url) }
        }
        return out
    }

    nonisolated static func isValidHexPubkey(_ pubkey: String) -> Bool {
        guard pubkey.count == 64 else { return false }
        return pubkey.unicodeScalars.allSatisfy { scalar in
            (scalar >= "0" && scalar <= "9")
                || (scalar >= "a" && scalar <= "f")
                || (scalar >= "A" && scalar <= "F")
        }
    }

    private static func fetchWithTimeout<T: Sendable>(
        seconds: TimeInterval,
        operation: @escaping @Sendable () async -> T
    ) async -> T? {
        guard seconds > 0 else { return nil }
        return await withTaskGroup(of: T?.self) { group in
            group.addTask { await operation() }
            group.addTask {
                try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }
}
