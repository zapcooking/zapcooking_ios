import Foundation
import Observation
import UIKit

@Observable
@MainActor
final class DmConversationViewModel: EmojiComposing {
    let keypair: Keypair
    /// Conversation participants excluding the local user, sorted (matches DmRepository.conversationKey ordering).
    let participants: [String]

    var messages: [DmMessage] = []
    var draft: String = ""
    /// Custom-emoji `:shortcode` autocomplete state (EmojiComposing).
    var emojiCandidates: [CustomEmoji] = []
    var emojiStartUtf16: Int?
    var sendError: String?
    var replyingTo: DmMessage?
    var isMiningPow: Bool = false
    var miningAttempts: Int = 0

    /// Per-participant resolved delivery relays (+ provenance) for the relay panel.
    /// Filled progressively by `loadRelayConfig`. Plain `var` so the panel observes it.
    var allParticipantRelays: [String: PeerDeliveryRelays] = [:]
    /// The local user's own kind-10050 DM relays, shown in the panel's "You" section.
    var userDmRelays: [String] = []
    /// Badge count: every participant relay url + our own DM relays. Mirrors Android.
    var relayCount: Int {
        allParticipantRelays.values.reduce(0) { $0 + $1.urls.count } + userDmRelays.count
    }

    @ObservationIgnored private let repo: DmRepository
    @ObservationIgnored private let logins: RelayLogins
    /// Per-conversation scoped kind-1059 subscription, open only while this view is on
    /// screen. Bounded + temporary (see `openScopedSubscription`) so it can't reintroduce
    /// the global-fan-out lag regression.
    @ObservationIgnored private var scopedSub: RelaySubscription?
    @ObservationIgnored private var scopedListener: Task<Void, Never>?
    @ObservationIgnored private var active = false
    @ObservationIgnored private let instanceId = String(UUID().uuidString.prefix(8)).lowercased()
    /// Photos and videos keyed by their temporary `pending:` id, kept so a failed upload can be
    /// retried without re-picking. Once there is a message to send, the message holds what's needed.
    @ObservationIgnored private(set) var outgoing: [String: Outgoing] = [:]
    /// Local media previews keyed by temp id, shown in the bubble until the Blossom
    /// upload finishes and the real (decryptable) media metadata is reconciled in.
    @ObservationIgnored private var localOutgoingMedia: [String: LocalOutgoingMedia] = [:]

    private static let indexerRelays = [
        "wss://relay.primal.net",
        "wss://nos.lol",
        "wss://relay.nostr.band",
        "wss://nostr.wine"
    ]

    /// Everything needed to upload again.
    struct Outgoing {
        let createdAt: Int
        var fileMetadata: EncryptedFileMetadata?
        let replyToId: String?
        let picked: PickedMedia
    }

    /// A local preview for an in-flight media message (before upload completes).
    struct LocalOutgoingMedia {
        let image: UIImage?
        let isVideo: Bool
        let dim: CGSize
    }

    init(keypair: Keypair, participants: [String], repo: DmRepository = .shared, logins: RelayLogins = .shared) {
        self.keypair = keypair
        self.participants = participants
        self.repo = repo
        self.logins = logins
    }

    var conversationKey: String {
        DmRepository.conversationKey(participants: participants + [keypair.pubkey])
    }

    func refresh() {
        messages = repo.conversation(conversationKey)?.messages ?? []
    }

    /// Preview for an in-flight media bubble, looked up by the message's (temp) id.
    func localPreview(for message: DmMessage) -> LocalOutgoingMedia? {
        localOutgoingMedia[message.id]
    }

    /// Begin replying to `message`. Ignored for a media message still uploading: its rumor
    /// id (and thus the reply e-tag) isn't final yet, so a reply would tag a parent that
    /// exists on no relay and resolves to nothing locally.
    func beginReply(to message: DmMessage) {
        guard !message.rumorId.hasPrefix(Self.pendingRumorPrefix) else { return }
        replyingTo = message
    }

    // MARK: - Lifecycle (relay config + scoped subscription)

    func start() async {
        guard !active else { return }
        active = true
        refresh()                       // instant paint from the cache
        await loadRelayConfig()         // populates the relay panel (network)
        guard active else { return }    // bail if we were dismissed mid-load
        openScopedSubscription()
    }

    func stop() {
        active = false
        scopedListener?.cancel()
        scopedListener = nil
        scopedSub?.cancel()
        scopedSub = nil
    }

    /// Resolve, for the relay panel, each participant's DM delivery relays (with source)
    /// plus our own DM relays. Seeds instantly from cache, then refreshes from the network.
    /// Mirrors Android `DmConversationViewModel` init.
    func loadRelayConfig() async {
        RelaySettingsRepository.shared.ensureLoaded(pubkey: keypair.pubkey)
        userDmRelays = RelaySettingsRepository.shared.dmRelays

        // Seed synchronously from the kind-10050 cache so the panel paints immediately.
        var map: [String: PeerDeliveryRelays] = [:]
        for p in participants {
            if let cached = RelayListRepository.shared.cachedDmRelays(p), !cached.isEmpty {
                map[p] = PeerDeliveryRelays(urls: cached, source: .dmRelays)
            }
        }
        if !map.isEmpty { allParticipantRelays = map }

        // Refresh each participant from the network, updating incrementally.
        for p in participants {
            let resolved = await PeerRelayResolver.resolveWithSource(pubkey: p)
            guard active else { return }
            if let resolved, !resolved.urls.isEmpty {
                map[p] = resolved
                allParticipantRelays = map
            }
        }
    }

    /// Open a TEMPORARY kind-1059 (#p:me) subscription on the union of the participants'
    /// DM/inbox relays + our own DM relays, capped to a handful of URLs. This widens
    /// coverage for THIS conversation (catching wraps that landed on relays the global
    /// subscription doesn't watch) without permanently pinning a no-`since` stream on every
    /// relay — it's torn down in `stop()` and rides the connection pool's cap + LRU + idle
    /// TTL, so it does not reintroduce the global-fan-out lag regression.
    private func openScopedSubscription() {
        guard scopedSub == nil else { return }
        let relays = scopedRelaySet()
        guard !relays.isEmpty else { return }
        let filter = NostrFilter(kinds: [Nip17.Kind.giftWrap], pTags: [keypair.pubkey])
        // Post-yield dedupe, same as the global DM subscription.
        let sub = RelayPool.subscribe(relays: relays, filter: filter, id: "dm-conv-\(instanceId)",
                                      dedupeBeforeYield: false)
        scopedSub = sub
        scopedListener = Task { [weak self] in
            for await (event, relayUrl) in sub.events {
                guard let self else { break }
                let result = await DmGiftWrapIngestor.ingest(event: event, relayUrl: relayUrl, keypair: self.keypair)
                if result?.conversationKey == self.conversationKey { self.refresh() }
            }
        }
    }

    /// Participant relays first (the point of the scoped sub), then our own DM relays,
    /// canonicalized + deduped + capped at 10 so the sub stays bounded.
    private func scopedRelaySet() -> [String] {
        var ordered: [String] = []
        for p in participants {
            if let d = allParticipantRelays[p] { ordered.append(contentsOf: d.urls) }
        }
        ordered.append(contentsOf: userDmRelays)
        var seen = Set<String>()
        var out: [String] = []
        for u in ordered {
            guard let n = RelayUrlValidator.canonicalize(u) else { continue }
            if seen.insert(n).inserted {
                out.append(n)
                if out.count >= 10 { break }
            }
        }
        return out
    }

    // MARK: - Sending (optimistic)

    /// Send the composer text. Inserts the bubble immediately (`.sending`), clears the
    /// composer, and mines + publishes in the background — reconciling to `.sent`/`.failed`.
    func send() {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        sendError = nil
        let reply = currentReplyRumorId()
        var createdAt = NostrClock.now()
        func rumor() -> Rumor {
            buildRumor(content: text, kind: Nip17.Kind.chatMessage, fileExtraTags: [], replyRumorId: reply, createdAt: createdAt)
        }
        // The same words twice in one second would be one and the same message.
        while messages.contains(where: { $0.rumorId == rumor().id }) { createdAt += 1 }
        let message = outgoingMessage(id: Self.makeTempId(), rumor: rumor(), replyToId: reply, fileMetadata: nil)
        repo.insertOptimistic(message, conversationKey: conversationKey)
        draft = ""
        replyingTo = nil
        refresh()
        let round = DmStore.round(of: keypair.pubkey)
        Task { await deliver(message, round: round) }
    }

    /// Send `picked` as a NIP-17 kind-15 file message. Shows a local preview bubble
    /// immediately, then encrypts + uploads to Blossom + publishes in the background.
    func sendFile(_ picked: PickedMedia) {
        sendError = nil
        let createdAt = NostrClock.now()
        let reply = currentReplyRumorId()
        let tempId = Self.makeTempId()
        localOutgoingMedia[tempId] = LocalOutgoingMedia(
            image: UIImage(data: picked.data), isVideo: picked.isVideo, dim: picked.dim
        )
        // No fileMetadata yet — the bubble renders from the local preview while uploading.
        repo.insertOptimistic(DmMessage(
            id: tempId, senderPubkey: keypair.pubkey, content: "", createdAt: createdAt, giftWrapId: tempId,
            rumorId: "\(Self.pendingRumorPrefix)\(tempId)", replyToId: reply, participants: participants, sendState: .sending
        ), conversationKey: conversationKey)
        outgoing[tempId] = Outgoing(createdAt: createdAt, replyToId: reply, picked: picked)
        replyingTo = nil
        refresh()
        let round = DmStore.round(of: keypair.pubkey)
        Task { await uploadAndDeliver(tempId: tempId, round: round) }
    }

    /// Sends a message again to those who don't have it, also after the app was closed. An upload
    /// that didn't finish starts over, as long as this screen still has the photo or video.
    func retry(_ message: DmMessage) {
        guard let message = repo.message(message.id, in: conversationKey), message.sendState != .sending else { return }
        // The last try shows its result before it's saved. Until then a tap changes nothing.
        guard !PrivateDelivery.isSending(message.rumorId, from: keypair.pubkey) else { return }
        sendError = nil
        guard message.unsent != nil || outgoing[message.id] != nil else {
            sendError = "Upload failed"
            return
        }
        repo.setOptimisticSendState(.sending, tempId: message.id, conversationKey: conversationKey)
        refresh()
        let round = DmStore.round(of: keypair.pubkey)
        Task {
            if message.unsent != nil {
                await deliver(message, round: round)
            } else {
                await uploadAndDeliver(tempId: message.id, round: round)
            }
        }
    }

    /// React to a DM message; fans the kind-7 (k=14) reaction out to all participants.
    /// Not to a photo or video still uploading: it has no final id yet, as in `beginReply`.
    func react(to message: DmMessage, picked: PickedEmoji) async {
        guard !message.rumorId.hasPrefix(Self.pendingRumorPrefix) else { return }
        do {
            try await DmReactionPublisher.react(
                message: message, participants: participants,
                conversationKey: conversationKey, keypair: keypair, picked: picked, logins: logins
            )
        } catch DmReactionPublisher.SendError.alreadyThere {
        } catch {
            sendError = PrivateDelivery.reactionRemoved
        }
        refresh()
    }

    // MARK: - Send internals

    private static func makeTempId() -> String { "\(DmMessage.pendingPrefix)\(UUID().uuidString)" }

    /// Sentinel rumor-id prefix for an in-flight media message whose real (deterministic)
    /// rumor id isn't known until its Blossom upload finishes. Such a message is NOT a valid
    /// reply target — its id can't be used in a reply e-tag yet.
    private static let pendingRumorPrefix = "pending-rumor:"

    /// The current reply target's rumor id, or nil if there's no reply or the target's rumor
    /// id isn't final yet (in-flight media) — guards against tagging a bogus parent on the wire.
    private func currentReplyRumorId() -> String? {
        guard let rid = replyingTo?.rumorId, !rid.hasPrefix(Self.pendingRumorPrefix) else { return nil }
        return rid
    }

    private func buildRumor(content: String, kind: Int, fileExtraTags: [[String]],
                            replyRumorId: String?, createdAt: Int) -> Rumor {
        // p-tags name the conversation participants (never ourselves) so every wrap — and
        // our own self-copy — computes the same rumor id and conversation key (NIP-17).
        var tags: [[String]] = participants.map { ["p", $0] }
        tags.append(contentsOf: fileExtraTags)
        tags.append(contentsOf: EmojiShortcode.emojiTags(in: content))
        if let replyRumorId { tags.append(["e", replyRumorId, "", "reply"]) }
        return Nip17.buildRumorRaw(senderPubkey: keypair.pubkey, kind: kind,
                                   tags: tags, content: content, createdAt: createdAt)
    }

    /// A chat with oneself: there is only the own copy.
    private var isAlone: Bool { participants.allSatisfy { $0 == keypair.pubkey } }

    /// A message that nobody has yet.
    private func outgoingMessage(id: String, rumor: Rumor, replyToId: String?, fileMetadata: EncryptedFileMetadata?) -> DmMessage {
        let emojiMap = Dictionary(
            EmojiShortcode.emojiTags(in: rumor.content).compactMap { $0.count >= 3 ? ($0[1], $0[2]) : nil },
            uniquingKeysWith: { first, _ in first }
        )
        return DmMessage(
            id: id, senderPubkey: keypair.pubkey, content: rumor.content, createdAt: rumor.createdAt,
            giftWrapId: id, rumorId: rumor.id, replyToId: replyToId, participants: participants,
            relayUrls: [], emojiMap: emojiMap, fileMetadata: fileMetadata, sendState: .sending,
            unsent: DmUnsent(rumor: rumor, missed: isAlone ? [keypair.pubkey] : participants.filter { $0 != keypair.pubkey }), checkedId: rumor.id
        )
    }

    /// Encrypt + upload the picked media, build the kind-15 rumor, then hand off to `deliver`.
    private func uploadAndDeliver(tempId: String, round: Int) async {
        guard let draft = outgoing[tempId] else { return }
        let picked = draft.picked

        // Images carry their bytes inline; videos live on disk. The person receiving the
        // file can read all of it, so the location goes before it's encrypted.
        let plain: Data
        var mime = picked.mime
        var size = picked.dim
        if picked.isVideo {
            guard let url = picked.sourceURL, let data = try? Data(contentsOf: url) else {
                fail(tempId: tempId, "Could not read video"); return
            }
            guard let clean = try? await VideoLocationCleaner.cleanInBackground(data) else {
                fail(tempId: tempId, VideoLocationCleaner.Uncleanable.message); return
            }
            plain = clean
        } else {
            guard let photo = try? await PhotoLocationCleaner.cleanInBackground(picked.data) else {
                fail(tempId: tempId, PhotoLocationCleaner.Uncleanable.message); return
            }
            plain = photo.data
            mime = photo.mime
            size = photo.dim
        }
        guard !plain.isEmpty else { fail(tempId: tempId, "Empty file"); return }

        let enc: EncryptedMedia.EncryptedFileResult
        do {
            enc = try await Task.detached(priority: .userInitiated) { try EncryptedMedia.encryptFile(plain) }.value
        } catch {
            fail(tempId: tempId, "Encrypt failed"); return
        }

        var servers = BlossomServerList.cached(for: keypair.pubkey)
        if servers.isEmpty { servers = await BlossomServerList.refresh(for: keypair.pubkey) }
        let uploadURL: String
        do {
            let result = try await BlossomClient.upload(
                bytes: enc.encryptedBytes, mime: "application/octet-stream",
                servers: servers, keypair: keypair
            )
            uploadURL = result.url
        } catch {
            fail(tempId: tempId, "Upload failed"); return
        }

        let dim = (size.width > 0 && size.height > 0)
            ? "\(Int(size.width))x\(Int(size.height))"
            : nil
        let fileTags = EncryptedMedia.buildKind15Tags(
            mimeType: mime, keyHex: enc.keyHex, nonceHex: enc.nonceHex,
            encryptedHash: enc.encryptedSha256Hex, originalHash: enc.originalSha256Hex,
            size: plain.count, dimensions: dim
        )
        let fileMeta = EncryptedFileMetadata(
            fileUrl: uploadURL, mimeType: mime, algorithm: EncryptedMedia.algorithm,
            keyHex: enc.keyHex, nonceHex: enc.nonceHex,
            encryptedHash: enc.encryptedSha256Hex, originalHash: enc.originalSha256Hex,
            size: plain.count, dimensions: dim, blurhash: nil
        )
        let rumor = buildRumor(content: uploadURL, kind: Nip17.Kind.fileMessage,
                               fileExtraTags: fileTags, replyRumorId: draft.replyToId,
                               createdAt: draft.createdAt)
        outgoing[tempId]?.fileMetadata = fileMeta
        // From here on, trying again sends it without another upload.
        let message = outgoingMessage(id: tempId, rumor: rumor, replyToId: draft.replyToId, fileMetadata: fileMeta)
        if repo.activeAccount == keypair.pubkey || repo.activeAccount.isEmpty {
            repo.reconcileOptimistic(tempId: tempId, conversationKey: conversationKey, final: message)
        }
        await deliver(message, round: round)
    }

    /// Sends it to everyone who doesn't have it, and the own copy once one of them has it. The own
    /// copy can only be read by this account, so it never makes the message count as sent, except in a chat
    /// with oneself.
    private func deliver(_ message: DmMessage, round: Int) async {
        guard !participants.isEmpty else {
            fail(tempId: message.id, "No recipient"); return
        }
        guard let unsent = message.unsent, PrivateDelivery.begin(message.rumorId, from: keypair.pubkey) else { return }
        let ownCopy = await sendToOthers(message, unsent, round: round)
        PrivateDelivery.end(message.rumorId, from: keypair.pubkey)
        if let ownCopy {
            let ownRelays = await resolveOwnRelays()
            _ = await PrivateDelivery.send(
                [PrivateDelivery.Copy(recipient: keypair.pubkey, wrap: ownCopy, relays: ownRelays)], from: keypair.pubkey
            )
        }
    }

    /// The own copy, when it's its turn: the message was sent for the first time.
    private func sendToOthers(_ saved: DmMessage, _ rest: DmUnsent, round: Int) async -> NostrEvent? {
        var message = saved, rest = rest
        // Saved before anything goes out: whatever happens to the app now, it can be sent again.
        message.sendState = .sending
        await keep(message, replacing: message.id, round: round)

        let first = participants.first { $0 != keypair.pubkey }
        for person in rest.missed {
            if let copy = rest.copies[person], NostrClock.now() - copy.at < DmUnsent.sameCopyFor { continue }
            // Mined for the first person only.
            let wrap = await wrap(rest.rumor, for: person, mines: person == first)
            rest.copies[person] = wrap.map { DmUnsent.Copy(wrap: $0.toJSON(), at: NostrClock.now()) }
        }
        message.unsent = rest
        await keep(message, replacing: message.id, round: round)

        let wraps = rest.copies.filter { rest.missed.contains($0.key) }.compactMapValues { NostrEvent.fromJSON($0.wrap) }
        let accepted: [String: [String]]
        if isAlone {
            // It comes back through our own subscriptions, maybe before it's saved under its id.
            if let own = wraps[keypair.pubkey], repo.activeAccount == keypair.pubkey { _ = repo.markGiftWrapSeen(own.id) }
            let relays = await resolveOwnRelays()
            accepted = await PrivateDelivery.send(
                wraps.map { PrivateDelivery.Copy(recipient: $0.key, wrap: $0.value, relays: relays) }, from: keypair.pubkey
            )
        } else {
            let addresses = await PrivateDelivery.addresses(of: rest.missed)
            accepted = await PrivateDelivery.deliver(wraps, to: addresses, from: keypair.pubkey)
        }
        rest.missed.removeAll { accepted[$0] != nil }
        rest.copies = rest.copies.filter { rest.missed.contains($0.key) }
        message.relayUrls.formUnion(accepted.values.joined())

        if message.isPending, accepted.isEmpty {
            message.unsent = rest
            message.sendState = .failed
            await keep(message, replacing: message.id, round: round)
            return nil
        }
        message.unsent = rest.missed.isEmpty ? nil : rest
        message.sendState = .sent
        guard message.isPending else {
            await keep(message, replacing: message.id, round: round)
            return nil
        }

        // Saved before the own copy goes out: the message is sent, and that can take a while.
        // The own copy comes back through our own subscriptions, so its id is the message's.
        let ownCopy = isAlone ? wraps[keypair.pubkey] : await wrap(rest.rumor, for: keypair.pubkey, mines: false)
        message.giftWrapId = ownCopy?.id ?? rest.rumor.id
        message.id = "\(message.giftWrapId):\(message.createdAt)"
        await keep(message, replacing: saved.id, round: round)
        outgoing.removeValue(forKey: saved.id)
        localOutgoingMedia.removeValue(forKey: saved.id)
        return isAlone ? nil : ownCopy
    }

    /// On screen when its account is open, and saved for that account in any case. Not any more
    /// once the account's messages were deleted.
    private func keep(_ message: DmMessage, replacing old: String, round: Int) async {
        guard round == DmStore.round(of: keypair.pubkey) else { return }
        // The row that was replaced: `giftWrapId` of a pending one is its id.
        let oldWrap = old == message.id ? message.giftWrapId : old
        var message = message
        let isOpen = repo.activeAccount == keypair.pubkey
        if isOpen {
            // Gone when the account was switched and switched back meanwhile.
            if !repo.reconcileOptimistic(tempId: old, conversationKey: conversationKey, final: message) {
                repo.insertOptimistic(message, conversationKey: conversationKey)
                _ = repo.markGiftWrapSeen(message.giftWrapId)
            }
            message = repo.message(message.id, in: conversationKey).map(repo.forSaving) ?? message
            refresh()
        }
        await DmStore.shared.save(message, replacing: oldWrap, ownerPubkey: keypair.pubkey, conversationKey: conversationKey,
                                  round: round, keepsReactions: !isOpen)
    }

    /// Nil when it can't be encrypted, for example without the signer app. The person counts as missed.
    private func wrap(_ rumor: Rumor, for person: String, mines: Bool) async -> NostrEvent? {
        let pow = PowPreferences.snapshot()
        let bits: Int? = mines && pow.dmEnabled ? pow.dmDifficulty : nil
        if bits != nil { isMiningPow = true; miningAttempts = 0 }
        defer { isMiningPow = false }
        return await Task.detached(priority: .userInitiated) { [keypair] in
            try? await Nip17.wrapRumorWithSigner(
                keypair: keypair, recipientPubkey: person, rumor: rumor, powTargetBits: bits,
                onPowProgress: { attempts in
                    Task { @MainActor [weak self] in self?.miningAttempts = attempts }
                }
            )
        }.value
    }

    /// Without a reason, the line under the message says it all.
    private func fail(tempId: String, _ error: String?) {
        repo.setOptimisticSendState(.failed, tempId: tempId, conversationKey: conversationKey)
        sendError = error
        refresh()
    }

    // MARK: - Relay resolution

    /// Relays the self-copy is published to — the same set this account listens on for
    /// incoming DMs (own kind-10050 ∪ NIP-65 read), so our other devices receive it.
    private func resolveOwnRelays() async -> [String] {
        let dm = await PeerRelayResolver.ownMessageRelays(of: keypair.pubkey, isActive: logins.isActive(keypair.pubkey))
        let read = await RelayListRepository.shared.getReadRelays(keypair.pubkey)
        let merged = canonical(dm + read)
        return merged.isEmpty ? Self.indexerRelays : merged
    }

    private func canonical(_ urls: [String]) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        for u in urls {
            guard let n = RelayUrlValidator.canonicalize(u) else { continue }
            if seen.insert(n).inserted { out.append(n) }
        }
        return out
    }
}
