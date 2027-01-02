import Foundation
import Observation

/// One-room chat view-model. Composes messages, sends them, manages reply
/// state, and surfaces relay errors. The room's data lives in the shared
/// `GroupRepository`; this VM is just the UI binding for one `(relayUrl, groupId)`.
@Observable
@MainActor
final class GroupRoomViewModel: EmojiComposing {

    let keypair: Keypair
    let relayUrl: String
    let groupId: String

    @ObservationIgnored let repository: GroupRepository
    @ObservationIgnored private let pool: GroupRelayPool

    var messageText: String = ""
    /// Custom-emoji `:shortcode` autocomplete state (EmojiComposing); `draft`
    /// bridges to the existing `messageText`.
    var draft: String {
        get { messageText }
        set { messageText = newValue }
    }
    var emojiCandidates: [CustomEmoji] = []
    var emojiStartUtf16: Int?
    var isSending: Bool = false
    var sendError: String?
    var replyTarget: GroupMessage?
    var relayError: String?

    init(keypair: Keypair, relayUrl: String, groupId: String, repository: GroupRepository,
         pool: GroupRelayPool = .shared) {
        self.keypair = keypair
        self.relayUrl = relayUrl
        self.groupId = groupId
        self.repository = repository
        self.pool = pool
    }

    var room: GroupRoom? {
        repository.getRoom(relayUrl: relayUrl, groupId: groupId)
    }

    /// The room's messages minus what this account has reported or blocked
    /// (`GroupRoom.visibleMessages`), so a report or a block visibly does
    /// something the moment it lands.
    var messages: [GroupMessage] {
        room?.visibleMessages ?? []
    }

    /// Strictly the relay's kind-39001 admin list, same gate Android uses for
    /// in-room moderation.
    var isAdmin: Bool { room?.admins.contains(keypair.pubkey) ?? false }

    // MARK: - Moderation (Guideline 1.2: report, block, remove)

    /// Report and Block both sign (a kind 1984; the NIP-51 block list), and
    /// `Signer` is local-key only, so a watch-only account gets neither.
    var canModerate: Bool { !keypair.isWatchOnly }

    /// Remove & ban: an admin on the relay's list who can also sign the
    /// kind 9001. A watch-only account listed as admin cannot.
    var canAdminister: Bool { canModerate && isAdmin }

    /// Who a confirmation dialog is about, resolved once so the dialog keeps
    /// its name while the row underneath re-renders (the reason
    /// `PostCardView` caches its `MuteCandidate`).
    struct ModerationCandidate: Equatable, Identifiable {
        let pubkey: String
        let displayName: String
        var id: String { pubkey }
    }

    func candidate(for pubkey: String) -> ModerationCandidate {
        let name = ProfileRepository.shared.get(pubkey)?.displayString ?? Nip19.shortNpub(hex: pubkey)
        return ModerationCandidate(pubkey: pubkey, displayName: name)
    }

    /// Per-message report: the shared `ReportSheet` (kind 1984), addressed to
    /// the pantry moderators plus this room's admins and published to the
    /// room's relay too. The message disappears once a relay takes it.
    func report(_ message: GroupMessage) {
        ReportPresenter.shared.present(.groupMessage(
            id: message.id,
            senderPubkey: message.senderPubkey,
            groupId: groupId,
            relayUrl: relayUrl,
            admins: room?.admins ?? []
        ))
    }

    /// Mute = the app-wide NIP-51 mute (`MuteRepository`): their messages
    /// leave this room and their posts leave every feed, and the list is
    /// republished. Same word and same store as the feed and profile menus.
    func blockAuthor(_ pubkey: String) {
        MuteRepository.shared.blockUser(
            pubkey, context: .groupRoom(groupId: groupId, relayUrl: relayUrl)
        )
    }

    /// Admin: kind 9001 on the room's relay. Pantry records a ban with the
    /// removal, so the member cannot rejoin by invite; the members list
    /// updates when the relay's next kind-39002 arrives. Returns why it
    /// failed, or nil.
    func removeFromRoom(_ pubkey: String, _ listVM: GroupListViewModel?) async -> RoomNotice? {
        guard let listVM else {
            return RoomNotice(title: Self.couldNotRemove, message: Self.listNotLoaded)
        }
        switch await listVM.removeUser(relayUrl: relayUrl, groupId: groupId, targetPubkey: pubkey) {
        case .success: return nil
        case .failure(let error): return Self.removalNotice(error)
        }
    }

    /// Admin: kind 9000 with the admin role. Returns why it failed, or nil.
    func promote(_ pubkey: String, _ listVM: GroupListViewModel?) async -> RoomNotice? {
        guard let listVM else {
            return RoomNotice(title: Self.couldNotPromote, message: Self.listNotLoaded)
        }
        switch await listVM.putUser(relayUrl: relayUrl, groupId: groupId, targetPubkey: pubkey, roles: ["admin"]) {
        case .success: return nil
        case .failure(let error): return Self.promotionNotice(error)
        }
    }

    static func describe(_ error: JoinError) -> String {
        switch error {
        case .rejected(let message): return describe(AdminError.rejected(message: message))
        case .timeout: return describe(AdminError.timeout)
        case .network: return describe(AdminError.network)
        case .authRequired: return describe(AdminError.notAuthenticated)
        case .invalidLink: return "That invite link isn't valid."
        }
    }

    static func describe(_ error: AdminError) -> String {
        switch error {
        case .notAuthenticated: return "The relay wants you signed in. Try again."
        case .rejected(let message): return message.isEmpty ? "The relay rejected the request." : "The relay rejected the request: \(message)"
        case .timeout: return "The relay didn't answer in time, so we don't know if it worked. Try again."
        case .network: return "Couldn't reach the relay."
        }
    }

    // With no answer the change may have worked, so none of these say it failed.

    /// `action` as in "Delete" or "Invite".
    static func describe(_ error: AdminError, action: String) -> String {
        error == .timeout ? describe(error) : "\(action) failed. \(describe(error))"
    }

    static func describeJoin(_ error: JoinError) -> String {
        error == .timeout ? describe(error) : "Join failed. \(describe(error))"
    }

    static func describeLeave(_ error: AdminError) -> String {
        let reason = "You may still be a member. \(describe(error))"
        return error == .timeout ? reason : "Couldn't leave the group. \(reason)"
    }

    /// The relay made the room. `error` is about its name and privacy.
    static func describeSettings(_ error: AdminError) -> String {
        error == .timeout
            ? "The room was created, but we don't know if its name and privacy were saved. Try again."
            : "The room was created, but its name and privacy weren't saved. \(describe(error))"
    }

    static let couldNotRemove = "Couldn't remove that member"
    static let couldNotPromote = "Couldn't promote that member"
    static let listNotLoaded = "The room list isn't loaded. Go back to Chat Rooms and try again."

    static func promotionNotice(_ error: AdminError) -> RoomNotice {
        RoomNotice(title: error == .timeout ? "We couldn't confirm the promotion" : couldNotPromote,
                   message: describe(error))
    }

    static func removalNotice(_ error: AdminError) -> RoomNotice {
        RoomNotice(title: error == .timeout ? "We couldn't confirm the removal" : couldNotRemove,
                   message: describe(error))
    }

    /// For a tapped room link.
    static func joinNotice(_ error: JoinError) -> RoomNotice {
        RoomNotice(title: error == .timeout ? "We couldn't confirm that you joined" : "Couldn't join the room",
                   message: describe(error))
    }

    func setReplyTarget(_ message: GroupMessage?) { replyTarget = message }
    func clearReplyTarget() { replyTarget = nil }
    func appendToText(_ suffix: String) { messageText += suffix }

    func sendMessage() async {
        let text = messageText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !isSending else { return }
        isSending = true
        sendError = nil
        defer { isSending = false }

        let replyInfo: (id: String, author: String)? = replyTarget.map { ($0.id, $0.senderPubkey) }

        // Auto-mention p-tags from any nostr:npub1... / nostr:nprofile1... in text.
        var extraTags: [[String]] = []
        let pattern = "nostr:(npub1[a-z0-9]+|nprofile1[a-z0-9]+)"
        if let regex = try? NSRegularExpression(pattern: pattern) {
            let range = NSRange(text.startIndex..., in: text)
            for match in regex.matches(in: text, range: range) {
                guard let r = Range(match.range, in: text) else { continue }
                let uri = String(text[r])
                guard let parsed = Nip19.decodeNostrUri(uri) else { continue }
                let pubkey: String?
                switch parsed {
                case .profileRef(let pk, _): pubkey = pk
                default: pubkey = nil
                }
                guard let pk = pubkey else { continue }
                if !extraTags.contains(where: { $0.count >= 2 && $0[0] == "p" && $0[1] == pk }) {
                    extraTags.append(["p", pk])
                }
            }
        }

        // NIP-30 emoji tags for any `:shortcode:` — prefer a URL already seen in
        // this room (collectEmojiUrls), then fall back to the user's own custom
        // emoji so a freshly-picked emoji never seen here is still tagged.
        let roomUrls = collectEmojiUrls(in: text)
        let ownMap = EmojiRepository.shared.resolvedCustomMap
        var emojiMap: [String: String] = [:]
        for tag in EmojiShortcode.emojiTags(in: text, resolve: { roomUrls[$0] ?? ownMap[$0] }) where tag.count >= 3 {
            extraTags.append(tag)
            emojiMap[tag[1]] = tag[2]
        }

        // Build tags inline + route signing through `Signer` so remote
        // (NIP-46) accounts dispatch to the active signer instead of trying
        // to use the empty-string privkey sentinel. Mirrors the tag layout
        // in `Nip29.buildChatMessage`.
        var tags: [[String]] = [["h", groupId, relayUrl]]
        if let replyInfo {
            tags.append(["q", replyInfo.id, relayUrl, replyInfo.author])
            tags.append(["p", replyInfo.author])
        }
        tags.append(contentsOf: extraTags)

        let event: NostrEvent
        do {
            event = try await Signer.sign(
                keypair: keypair,
                kind: Nip29.kindChatMessage,
                tags: tags,
                content: text
            )
        } catch {
            sendError = "Sign failed"
            return
        }

        // Right after the app opens, the relay may refuse a message that comes before the login.
        let result = await pool.publishWithAuthRetry(event, to: relayUrl)
        switch result {
        case .ok, .duplicate, .timeout:
            // Optimistic local insert.
            let msg = GroupMessage(id: event.id, senderPubkey: keypair.pubkey,
                                   content: text, createdAt: event.createdAt,
                                   replyToId: replyInfo?.id, emojiTags: emojiMap)
            repository.addMessage(msg, relayUrl: relayUrl, groupId: groupId)
            // Sending can take a while, so what was typed or chosen in the meantime stays.
            if messageText.trimmingCharacters(in: .whitespacesAndNewlines) == text { messageText = "" }
            if replyTarget?.id == replyInfo?.id { replyTarget = nil }
        case .rejected(let m):
            sendError = m
        case .authRequired:
            sendError = "Relay requires authentication"
        case .network:
            sendError = "Network error"
        }
    }

    /// Find every `:shortcode:` in `text` and return the subset whose URL we
    /// already know from messages or reactions previously seen in this room.
    private func collectEmojiUrls(in text: String) -> [String: String] {
        guard let room = room else { return [:] }
        let regex = try? NSRegularExpression(pattern: #":([a-zA-Z0-9_-]+):"#)
        guard let regex else { return [:] }
        let nsText = text as NSString
        var seen = Set<String>()
        var result: [String: String] = [:]
        regex.enumerateMatches(in: text, range: NSRange(location: 0, length: nsText.length)) { match, _, _ in
            guard let match = match, match.numberOfRanges >= 2 else { return }
            let codeRange = match.range(at: 1)
            guard codeRange.location != NSNotFound else { return }
            let code = nsText.substring(with: codeRange)
            guard seen.insert(code).inserted else { return }
            // Look in known per-room URLs (collected on incoming reactions) and any cached
            // emoji tags from earlier messages in this room.
            if let url = room.reactionEmojiUrls[code] {
                result[code] = url
            } else if let url = room.messages.lazy.compactMap({ $0.emojiTags[code] }).first {
                result[code] = url
            }
        }
        return result
    }

    func sendReaction(messageId: String, targetPubkey: String, emoji: String) async {
        // Tag layout mirrors `Nip29.buildReaction`; signing routes through
        // `Signer` for remote (NIP-46) account compatibility.
        let tags: [[String]] = [
            ["e", messageId],
            ["p", targetPubkey],
            ["h", groupId],
            ["k", String(Nip29.kindChatMessage)]
        ]
        let event: NostrEvent
        do {
            event = try await Signer.sign(keypair: keypair, kind: 7, tags: tags, content: emoji)
        } catch {
            return
        }
        // Optimistic local update.
        let added = repository.addReaction(messageId: messageId, reactorPubkey: keypair.pubkey,
                                           emoji: emoji, emojiUrl: nil,
                                           relayUrl: relayUrl, groupId: groupId)
        // Like a message: right after the app opens, the relay wants the login first.
        switch await pool.publishWithAuthRetry(event, to: relayUrl) {
        case .ok, .duplicate, .timeout:
            break
        case .rejected, .authRequired, .network:
            // Nobody else gets it. One that was there before this call stays.
            guard added else { return }
            repository.removeReaction(messageId: messageId, reactorPubkey: keypair.pubkey,
                                      emoji: emoji, relayUrl: relayUrl, groupId: groupId)
        }
    }
}
