import Foundation
import os

/// Outcome of a successful chat/file ingest — enough for the caller to refresh
/// its snapshot and prefetch the relevant profiles.
struct DmIngestResult {
    let conversationKey: String
    /// Conversation participants excluding the local user (from the rumor's p-tags).
    let participants: [String]
    /// The rumor author (real sender).
    let senderPubkey: String
}

/// Shared decrypt + materialize path for incoming NIP-17 gift wraps (kind 1059).
///
/// Used by BOTH the global DM subscription (`MessagesViewModel`) and the
/// per-conversation scoped subscription (`DmConversationViewModel`), so the
/// dedup / decrypt-retry / safety-filter / routing / materialization ordering
/// lives in exactly one place. `DmRepository`'s `seenGiftWraps` set + composite-id
/// merge make overlapping delivery across the two subscriptions idempotent, so it
/// is safe for both to feed this with the same wraps.
@MainActor
enum DmGiftWrapIngestor {
    static let log = Logger(subsystem: "wisp", category: "dm")

    /// Wrap count per ephemeral sender pubkey, for the flood check.
    private static var recentWrapTimestamps: [String: [Date]] = [:]
    private static let floodWindow: TimeInterval = 60
    private static let floodMaxWrapsPerWindow = 5
    /// Timestamps of every wrap-decrypt attempt, for the global budget.
    private static var wrapAttemptTimes: [Date] = []
    private static let wrapBudgetWindow: TimeInterval = 60
    private static let wrapBudgetMax = 30
    /// Recent signer refusals, and the pause they trigger.
    private static var refusalTimes: [Date] = []
    private static var refusalCooldownUntil: Date?
    private static let refusalWindow: TimeInterval = 60
    private static let refusalCooldownMax = 3
    private static let refusalCooldownDuration: TimeInterval = 300

    private static func isOverWrapBudget() -> Bool {
        let now = Date()
        wrapAttemptTimes = wrapAttemptTimes.filter { now.timeIntervalSince($0) < wrapBudgetWindow }
        return wrapAttemptTimes.count >= wrapBudgetMax
    }

    private static func recordWrapAttempt() {
        wrapAttemptTimes.append(Date())
    }

    /// True when this ephemeral pubkey has sent more than
    /// `floodMaxWrapsPerWindow` wraps inside `floodWindow`.
    private static func isFlood(from wrapPubkey: String) -> Bool {
        let now = Date()
        var stamps = (recentWrapTimestamps[wrapPubkey] ?? []).filter {
            now.timeIntervalSince($0) < floodWindow
        }
        stamps.append(now)
        recentWrapTimestamps[wrapPubkey] = stamps
        if recentWrapTimestamps.count > 500 {
            recentWrapTimestamps = recentWrapTimestamps.filter { !$0.value.isEmpty }
        }
        return stamps.count > floodMaxWrapsPerWindow
    }

    /// Transport-level failures deserve the bounded retry; everything the
    /// signer itself refused will reproduce identically on every attempt.
    private static func isTransientDecryptFailure(_ error: Error) -> Bool {
        // Nip17.unwrapGiftWrapWithSigner wraps both decrypt RPC errors in
        // Nip17.Error.decryptFailed; look through it at the cause.
        if case Nip17.Error.decryptFailed(let underlying?) = error {
            return isTransientDecryptFailure(underlying)
        }
        guard let e = error as? Nip46.NipError else { return false }
        switch e {
        case .timeout, .notConnected, .relaysUnreachable:
            return true
        default:
            return false
        }
    }

    /// Decrypt and ingest one gift wrap. Returns a `DmIngestResult` only when a
    /// chat/file message was materialized into the repository (so the caller can
    /// refresh that snapshot); returns `nil` when the wrap was a duplicate, a
    /// non-chat rumor (routed through `PrivateInteractionRouter`), dropped by the
    /// safety filter, or failed to decrypt.
    @discardableResult
    static func ingest(event: NostrEvent, relayUrl: String, keypair: Keypair) async -> DmIngestResult? {
        let repo = DmRepository.shared
        guard event.kind == Nip17.Kind.giftWrap else { return nil }
        // Read-only dedup across relays (cheap) before attempting decryption (expensive).
        // We do NOT mark the wrap seen here — that happens only after a successful decrypt
        // (`DmRepository.addMessage`), so a transient signer/decrypt failure is retried on
        // the next periodic REQ instead of being silently dropped for the session.
        guard !repo.isGiftWrapSeen(event.id) else { return nil }
        // Refusal cooldown: a burst of signer refusals ("Invalid MAC") means
        // an active spam wave — pause wrap decryption for a few minutes so
        // the signer app isn't notified per wrap. Wraps stay unseen; real
        // messages arrive when the cooldown lifts.
        if let until = refusalCooldownUntil, Date() < until { return nil }
        // Global budget: bounds wrap-decrypt attempts per minute so a firehose
        // with rotating ephemeral keys can't churn the machine. Over-budget
        // wraps stay unseen — retried on a later REQ once the window frees —
        // so a legitimate burst is delayed, never dropped.
        if isOverWrapBudget() { return nil }
        recordWrapAttempt()
        // Flood control: a remote account pays a signer round-trip per wrap, so
        // a wrap firehose (spam bots reusing one ephemeral key) must not become
        // a signer-app notification flood. Legitimate senders never come close.
        if isFlood(from: event.pubkey) {
            _ = repo.markGiftWrapSeen(event.id)
            log.notice("gift-wrap flood from \(event.pubkey, privacy: .public): dropped without decrypt")
            return nil
        }

        let rumor: Rumor
        do {
            rumor = try await Nip17.unwrapGiftWrapWithSigner(keypair: keypair, giftWrap: event)
        } catch {
            // Distinguish retry-worthy from deterministic. A signer refusal
            // ("Invalid MAC" = the wrap was never encrypted to this key,
            // "Invalid base64" = garbage) will fail identically every time,
            // so mark the wrap seen now; retrying only spams the signer app
            // again. Only transport-level failures (signer offline, relay
            // unreachable, timeout) keep the bounded retry.
            let transient = isTransientDecryptFailure(error)
            var gaveUp = transient
                ? repo.recordDecryptFailure(event.id)
                : repo.markGiftWrapSeen(event.id)
            if !transient {
                // A refusal can never succeed — remember it across launches
                // and arm the cooldown if refusals are arriving in a burst.
                repo.markGiftWrapRefused(event.id)
                let now = Date()
                refusalTimes = refusalTimes.filter { now.timeIntervalSince($0) < refusalWindow }
                refusalTimes.append(now)
                if refusalTimes.count >= refusalCooldownMax {
                    refusalCooldownUntil = now.addingTimeInterval(refusalCooldownDuration)
                    refusalTimes.removeAll()
                    gaveUp = true
                }
            }
            log.error("DM gift-wrap decrypt failed (transient=\(transient, privacy: .public) gaveUp=\(gaveUp, privacy: .public)) id=\(event.id, privacy: .public) relay=\(relayUrl, privacy: .public) error=\(String(describing: error), privacy: .public)")
            return nil
        }

        // Chat (kind-14) and file (kind-15) messages are materialized inline since they
        // mutate the per-conversation snapshot. Other rumor kinds — private replies
        // (kind-1) and private reactions (kind-7, incl. DM reactions with k=14) — route
        // through the shared router.
        guard rumor.kind == Nip17.Kind.chatMessage || rumor.kind == Nip17.Kind.fileMessage else {
            await PrivateInteractionRouter.handleRumor(
                rumor: rumor,
                giftWrap: event,
                relayUrl: relayUrl,
                keypair: keypair
            )
            return nil
        }

        // Safety check on the inner rumor — kind:1059 wrappers are pure transport so we filter
        // on what's actually inside.
        let safetyEvent = NostrEvent(
            id: rumor.id, pubkey: rumor.pubkey, kind: rumor.kind, createdAt: rumor.createdAt,
            tags: rumor.tags, content: rumor.content, sig: ""
        )
        if SafetyFilter.shared.shouldDrop(event: safetyEvent, context: .messages) {
            // Treat as handled so we don't re-decrypt a muted/blocked sender's wrap every REQ.
            _ = repo.markGiftWrapSeen(event.id)
            return nil
        }

        let participants = Nip17.getConversationParticipants(rumor: rumor, myPubkey: keypair.pubkey)
        if DmRepository.isHidden(sender: rumor.pubkey, participants: participants) {
            _ = repo.markGiftWrapSeen(event.id)
            return nil
        }
        let convKey = DmRepository.conversationKey(participants: participants + [keypair.pubkey])
        // Sent again later in a new gift wrap, to someone who had it after all.
        if repo.hasMessage(checkedId: rumor.id, from: rumor.pubkey, in: convKey, notFrom: event.id) {
            repo.markGiftWrapRefused(event.id) // remembered, so it isn't opened again at every start
            return nil
        }
        // Prefer the NIP-10 "reply"-marked e-tag, falling back to the first e-tag.
        let replyTo = rumor.tags.first { $0.count >= 4 && $0[0] == "e" && $0[3] == "reply" }?[1]
            ?? rumor.tags.first { $0.count >= 2 && $0[0] == "e" }?[1]
        // NIP-30 custom-emoji shortcode → URL map carried on the rumor.
        var emojiMap: [String: String] = [:]
        for t in rumor.tags where t.count >= 3 && t[0] == "emoji" { emojiMap[t[1]] = t[2] }
        // Kind-15: parse the encrypted-file metadata; content holds the Blossom URL.
        let fileMeta = rumor.kind == Nip17.Kind.fileMessage
            ? EncryptedMedia.parseKind15Tags(rumor.tags, fileUrl: rumor.content)
            : nil

        let msg = DmMessage(
            // The composite id keeps the UNCLAMPED rumor timestamp — it must match the
            // sender-side reconcile id (DmConversationViewModel.deliver) or the self-echo
            // dedup breaks. Only the sort/display field below is clamped.
            id: "\(event.id):\(rumor.createdAt)",
            senderPubkey: rumor.pubkey,
            content: rumor.content,
            // Clamp so a sender with a fast clock can't pin their message below
            // every subsequent (correctly-stamped) reply.
            createdAt: NostrClock.clampIncoming(rumor.createdAt),
            giftWrapId: event.id,
            rumorId: rumor.id,
            replyToId: replyTo,
            participants: participants,
            relayUrls: relayUrl.isEmpty ? [] : [relayUrl],
            emojiMap: emojiMap,
            fileMetadata: fileMeta,
            checkedId: rumor.id
        )
        repo.addMessage(msg, conversationKey: convKey)
        return DmIngestResult(conversationKey: convKey, participants: participants, senderPubkey: rumor.pubkey)
    }
}
