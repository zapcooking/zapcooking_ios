import Foundation
#if canImport(UIKit)
import UIKit
#endif

/// In-memory store for decrypted DM rumors, backed by `DmStore` (ObjectBox) for
/// durability across cold start. Mirrors Android's `DmRepository` + `DmPersistence`:
/// the in-memory `conversations` cache is hydrated from disk on `bind`, and every
/// new message / reaction is written back through the debounced `DmStore`.
@MainActor
@Observable
final class DmRepository {
    static let shared = DmRepository()

    /// Posted (userInfo["conversationKey"]) whenever a conversation's messages/reactions
    /// change, so an OPEN `DmConversationView` live-updates regardless of which subscription
    /// (global or per-conversation) delivered the wrap. Mirrors the kind-1 `.nostrEventPublished`
    /// bridge used by threads.
    static let conversationDidUpdate = Notification.Name("DmConversationDidUpdate")

    /// conversationKey → ordered messages (ascending by createdAt)
    private(set) var conversations: [String: [DmMessage]] = [:]
    /// Track gift wrap ids we've already processed (across multiple relays). Hydrated
    /// from disk on `bind` so a relay re-stream after restart doesn't re-decrypt.
    private var seenGiftWraps: Set<String> = []
    /// Wrap ids the signer REFUSED ("Invalid MAC" — spam tagged to us but
    /// encrypted to someone else, or garbage). Persisted per account: these
    /// can never decrypt, so a relaunch must not re-request them and ping
    /// the signer app again.
    private var refusedGiftWraps: Set<String> = []
    /// giftWrapId → saved reactions by accounts the app blocks.
    private var hiddenReactions: [String: [DmReaction]] = [:]
    private nonisolated static let refusedWrapsKeyPrefix = "dm_refused_wraps_"
    /// rumorId → (conversationKey, messageId), used to attach reactions/zaps.
    private var rumorIndex: [String: (convKey: String, msgId: String)] = [:]
    /// Reactions whose target message hasn't arrived yet (gift wraps stream out of
    /// order). Applied when the target message is added. Session-only.
    private var pendingReactions: [String: [DmReaction]] = [:]
    /// Per-wrap decrypt-failure counts (session-only, never persisted) so a transient
    /// signer/decrypt failure is retried on the next REQ but a permanently-bad wrap
    /// eventually stops busy-looping.
    private var failedGiftWraps: [String: Int] = [:]

    private var activePubkey: String = ""
    private var hydratedFor: String = ""

    /// Wall-clock floor for firing incoming-DM effects. Initialized at
    /// app-launch and bumped to `now` every time the app re-enters the
    /// foreground, so an overnight backlog of gift wraps doesn't buzz the
    /// user when they reopen the app. Mirrors NotificationRepository.
    private var soundEligibleAfter: Int = Int(Date().timeIntervalSince1970)

    init() {
        #if canImport(UIKit)
        NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.soundEligibleAfter = Int(Date().timeIntervalSince1970)
            }
        }
        #endif
    }

    /// The pubkey this repository's in-memory state currently belongs to. Used by senders to
    /// confirm the active account hasn't changed out from under an in-flight optimistic send.
    var activeAccount: String { activePubkey }

    /// Comma-joined sorted participant pubkeys; stable across sender/receiver.
    nonisolated static func conversationKey(participants: [String]) -> String {
        Set(participants).sorted().joined(separator: ",")
    }

    func bind(activePubkey: String) {
        guard activePubkey != self.activePubkey else { return }
        self.activePubkey = activePubkey
        // Reset volatile state when switching accounts.
        conversations = [:]
        seenGiftWraps = []
        hiddenReactions = [:]
        rumorIndex = [:]
        pendingReactions = [:]
        failedGiftWraps = [:]
        refusedGiftWraps = Set(UserDefaults.standard.stringArray(
            forKey: Self.refusedWrapsKeyPrefix + activePubkey
        ) ?? [])
        hydratedFor = ""
    }

    /// Hydrate persisted conversations from disk into the in-memory cache. Idempotent
    /// per account. Awaited by `MessagesViewModel.start` before its first snapshot so
    /// stored DMs show on cold start even with no live relay traffic.
    func hydrateIfNeeded() async {
        let owner = activePubkey
        guard !owner.isEmpty, hydratedFor != owner else { return }
        hydratedFor = owner
        let entries = await DmStore.shared.loadAll(ownerPubkey: owner)
        guard activePubkey == owner else { return }  // account switched mid-load
        applyHydration(entries)
    }

    @discardableResult
    func addMessage(_ msg: DmMessage, conversationKey: String) -> Bool {
        // Dedupe by composite id (giftWrapId:rumorCreatedAt) while merging relayUrls.
        guard upsertInMemory(msg, conversationKey: conversationKey) else {
            seenGiftWraps.insert(msg.giftWrapId)
            return false
        }
        // Mark seen only after a successful insert — a transient decrypt failure
        // upstream leaves the wrap unseen so the periodic REQ retries it.
        seenGiftWraps.insert(msg.giftWrapId)
        bumpLatestWrapTs(msg.createdAt)
        fireIncomingEffects(for: msg)
        persist(msg, conversationKey: conversationKey)

        // Apply any reactions that arrived before this message.
        if let pend = pendingReactions.removeValue(forKey: msg.rumorId), !pend.isEmpty {
            for r in pend {
                _ = addReaction(conversationKey: conversationKey, targetRumorId: msg.rumorId, reaction: r)
            }
        }
        notifyConversationUpdated(conversationKey)
        return true
    }

    /// Insert (or merge-by-composite-id) a message into the in-memory conversation,
    /// keeping it sorted and the rumor index current. Pure in-memory bookkeeping —
    /// does NOT persist, mark wraps seen, fire haptics, or apply buffered reactions;
    /// callers layer those on. Returns false when it merged into an existing row
    /// (duplicate id), unioning relay URLs.
    @discardableResult
    private func upsertInMemory(_ msg: DmMessage, conversationKey: String) -> Bool {
        var existing = conversations[conversationKey] ?? []
        if let i = existing.firstIndex(where: { $0.id == msg.id }) {
            var merged = existing[i]
            merged.relayUrls.formUnion(msg.relayUrls)
            existing[i] = merged
            conversations[conversationKey] = existing
            return false
        }
        existing.append(msg)
        // Tie-break equal timestamps by id so clamped messages keep a stable order.
        existing.sort { ($0.createdAt, $0.id) < ($1.createdAt, $1.id) }
        conversations[conversationKey] = existing
        rumorIndex[msg.rumorId] = (conversationKey, msg.id)
        return true
    }

    // MARK: - Optimistic outgoing messages

    /// Insert an in-flight optimistic outgoing message (`.sending`). In memory only: the sender
    /// saves it itself (`DmStore.save`), also after an account switch. Promoted to a real row by
    /// `reconcileOptimistic` once a relay of at least one other person accepts it.
    func insertOptimistic(_ msg: DmMessage, conversationKey: String) {
        upsertInMemory(msg, conversationKey: conversationKey)
        notifyConversationUpdated(conversationKey)
    }

    /// Promote the optimistic row identified by `tempId` to its delivered form:
    /// swap in `final` (which carries the real composite id, giftWrapId, relayUrls,
    /// content/file metadata and `.sent` state), refresh the rumor index, mark the
    /// self-wrap seen so the relay echo dedups. Not saved here. Returns false if the
    /// optimistic row is gone (e.g. the account switched and cleared state).
    @discardableResult
    func reconcileOptimistic(tempId: String, conversationKey: String, final: DmMessage) -> Bool {
        guard var arr = conversations[conversationKey],
              let i = arr.firstIndex(where: { $0.id == tempId }) else { return false }
        rumorIndex.removeValue(forKey: arr[i].rumorId)
        let reactions = arr[i].reactions // may have arrived meanwhile
        arr[i] = final
        if !reactions.isEmpty { arr[i].reactions = reactions }
        arr.sort { $0.createdAt < $1.createdAt }
        conversations[conversationKey] = arr
        rumorIndex[final.rumorId] = (conversationKey, final.id)
        seenGiftWraps.insert(final.giftWrapId)
        // The chat may have been opened again since it was sent, with a screen of its own.
        notifyConversationUpdated(conversationKey)
        return true
    }

    /// Flip the optimistic row identified by `tempId` to a new send state (in-memory
    /// only). Used to mark a send `.failed` (tap-to-retry) and back to `.sending` on retry.
    func setOptimisticSendState(_ state: DmMessage.SendState, tempId: String, conversationKey: String) {
        guard var arr = conversations[conversationKey],
              let i = arr.firstIndex(where: { $0.id == tempId }) else { return }
        arr[i].sendState = state
        conversations[conversationKey] = arr
        notifyConversationUpdated(conversationKey)
    }

    /// Attach a reaction (kind-7 `k=14`) to a message by its rumor id. Deduped by
    /// (author, emoji). If the target message hasn't arrived yet, the reaction is
    /// buffered and applied when it does.
    @discardableResult
    func addReaction(conversationKey: String, targetRumorId: String, reaction: DmReaction, isSaved: Bool = true) -> Bool {
        guard !MuteRepository.isAppBlocked(reaction.authorPubkey) else { return false }
        var convKey = conversationKey
        var index: Int?
        if let mapped = rumorIndex[targetRumorId] {
            convKey = mapped.convKey
            index = conversations[convKey]?.firstIndex(where: { $0.id == mapped.msgId })
        }
        if index == nil {
            index = conversations[convKey]?.firstIndex(where: { $0.rumorId == targetRumorId })
        }
        guard let i = index, var arr = conversations[convKey] else {
            // Out-of-order: stash until the target message arrives.
            var pend = pendingReactions[targetRumorId] ?? []
            if !pend.contains(where: { $0.authorPubkey == reaction.authorPubkey && $0.emoji == reaction.emoji }) {
                pend.append(reaction)
                pendingReactions[targetRumorId] = pend
            }
            return false
        }
        var msg = arr[i]
        if msg.reactions.contains(where: { $0.authorPubkey == reaction.authorPubkey && $0.emoji == reaction.emoji }) {
            return false
        }
        msg.reactions.append(reaction)
        arr[i] = msg
        conversations[convKey] = arr
        if isSaved { persist(msg, conversationKey: convKey) }
        notifyConversationUpdated(convKey)
        return true
    }

    func hasReaction(conversationKey: String, targetRumorId: String, by author: String, emoji: String) -> Bool {
        let conversationKey = rumorIndex[targetRumorId]?.convKey ?? conversationKey
        return conversations[conversationKey]?.first { $0.rumorId == targetRumorId }?
            .reactions.contains { $0.authorPubkey == author && $0.emoji == emoji } == true
    }

    /// Saves a reaction that was added with `isSaved: false`, once somebody has it.
    func saveReactions(conversationKey: String, targetRumorId: String) {
        let conversationKey = rumorIndex[targetRumorId]?.convKey ?? conversationKey
        guard let msg = conversations[conversationKey]?.first(where: { $0.rumorId == targetRumorId }) else { return }
        persist(msg, conversationKey: conversationKey)
    }

    /// Takes back a reaction that didn't reach anybody.
    func removeReaction(conversationKey: String, targetRumorId: String, by author: String, emoji: String) {
        // Where `addReaction` put it.
        let conversationKey = rumorIndex[targetRumorId]?.convKey ?? conversationKey
        guard var arr = conversations[conversationKey],
              let i = arr.firstIndex(where: { $0.rumorId == targetRumorId }) else { return }
        arr[i].reactions.removeAll { $0.authorPubkey == author && $0.emoji == emoji }
        conversations[conversationKey] = arr
        persist(arr[i], conversationKey: conversationKey)
        notifyConversationUpdated(conversationKey)
    }

    private func notifyConversationUpdated(_ conversationKey: String) {
        NotificationCenter.default.post(
            name: Self.conversationDidUpdate, object: nil,
            userInfo: ["conversationKey": conversationKey]
        )
    }

    /// Sound and haptic for an incoming DM.
    ///
    /// Android treats a DM exactly like a reply — same sound, same pulse —
    /// and iOS previously buzzed and stayed silent. Android's ICQ flower
    /// burst rides along with both there; that is a Wisp convention and is
    /// not ported. Rules in `NotificationEffectPlan`.
    private func fireIncomingEffects(for msg: DmMessage) {
        guard msg.senderPubkey != activePubkey else { return }
        guard msg.createdAt >= soundEligibleAfter else { return }
        #if canImport(UIKit)
        guard UIApplication.shared.applicationState == .active else { return }
        #endif
        NotificationEffectPlan.plan(
            for: .dm,
            soundsOn: AppSettings.shared.notificationSoundsEnabled,
            typeEnabled: NotificationFilterStore.loadActive().contains(.dms)
        ).fire()
    }

    /// Read-only check used by the ingest path before attempting (expensive) decrypt.
    func isGiftWrapSeen(_ giftWrapId: String) -> Bool {
        seenGiftWraps.contains(giftWrapId) || refusedGiftWraps.contains(giftWrapId)
    }

    /// Persist a wrap the signer refused. Deterministic failures can never
    /// succeed, so this survives relaunches — otherwise every launch re-asks
    /// the signer to decrypt the same spam and re-triggers its notifications.
    func markGiftWrapRefused(_ giftWrapId: String) {
        guard refusedGiftWraps.insert(giftWrapId).inserted else { return }
        seenGiftWraps.insert(giftWrapId)
        guard !activePubkey.isEmpty else { return }
        let key = Self.refusedWrapsKeyPrefix + activePubkey
        var ids = UserDefaults.standard.stringArray(forKey: key) ?? []
        ids.append(giftWrapId)
        if ids.count > 1000 { ids = Array(ids.suffix(500)) }
        UserDefaults.standard.set(ids, forKey: key)
    }

    /// Pre-seed dedup for self-wraps we publish, so the relay echo doesn't re-insert.
    func markGiftWrapSeen(_ giftWrapId: String) -> Bool {
        seenGiftWraps.insert(giftWrapId).inserted
    }

    /// Record a decrypt failure. Returns true once we've given up (and marks the wrap
    /// seen so the periodic re-REQ stops re-delivering it this session). Not persisted,
    /// so a fresh launch retries — covers transient remote-signer outages.
    @discardableResult
    func recordDecryptFailure(_ giftWrapId: String, maxAttempts: Int = 3) -> Bool {
        let n = (failedGiftWraps[giftWrapId] ?? 0) + 1
        failedGiftWraps[giftWrapId] = n
        if n >= maxAttempts {
            seenGiftWraps.insert(giftWrapId)
            return true
        }
        return false
    }

    func conversationList() -> [DmConversation] {
        conversations.compactMap { (key, msgs) -> DmConversation? in
            guard let last = msgs.last else { return nil }
            return DmConversation(conversationKey: key,
                                  participants: last.participants,
                                  messages: msgs,
                                  lastMessageAt: last.createdAt)
        }
        .sorted { $0.lastMessageAt > $1.lastMessageAt }
    }

    func conversation(_ key: String) -> DmConversation? {
        guard let msgs = conversations[key], let last = msgs.last else { return nil }
        return DmConversation(conversationKey: key,
                              participants: last.participants,
                              messages: msgs,
                              lastMessageAt: last.createdAt)
    }

    func message(_ id: String, in conversationKey: String) -> DmMessage? {
        conversations[conversationKey]?.first { $0.id == id }
    }

    /// Whether the same message already came in another gift wrap. Only by an id calculated here:
    /// `rumorId` can be the one the sender wrote, in a message saved by an older version.
    func hasMessage(checkedId: String, from sender: String, in conversationKey: String, notFrom giftWrapId: String) -> Bool {
        conversations[conversationKey]?.contains {
            $0.checkedId == checkedId && $0.senderPubkey == sender && !$0.isPending && $0.giftWrapId != giftWrapId
        } == true
    }

    // MARK: - Persistence

    static func isHidden(sender: String, participants: [String]) -> Bool {
        (participants + [sender]).contains { MuteRepository.isAppBlocked($0) }
    }

    /// `msg` with its hidden reactions put back, so saving it again doesn't erase them.
    func forSaving(_ msg: DmMessage) -> DmMessage {
        guard let hidden = hiddenReactions[msg.giftWrapId] else { return msg }
        var copy = msg
        copy.reactions = hidden + msg.reactions
        return copy
    }

    private func persist(_ msg: DmMessage, conversationKey: String) {
        let owner = activePubkey
        // A photo or video still uploading has nothing to send yet. It's saved once it does.
        guard !owner.isEmpty, !(msg.isPending && msg.unsent == nil) else { return }
        let msg = forSaving(msg)
        DmStore.shared.enqueue(ownerPubkey: owner, conversationKey: conversationKey, msg: msg)
    }

    /// Conversations with an account the app blocks stay hidden, as do its reactions.
    /// Nothing is removed from the phone; see `forSaving`.
    func applyHydration(_ entries: [(convKey: String, msg: DmMessage)]) {
        // The account's own only: somebody else can write any id into theirs.
        let sent = Set(entries.filter { !$0.msg.isPending && $0.msg.senderPubkey == activePubkey }.map { "\($0.convKey)|\($0.msg.rumorId)" })
        for (convKey, saved) in entries {
            // Saved again under its final id, and closed before the first row was gone.
            if saved.isPending, sent.contains("\(convKey)|\(saved.rumorId)") { continue }
            guard seenGiftWraps.insert(saved.giftWrapId).inserted else { continue }
            if Self.isHidden(sender: saved.senderPubkey, participants: saved.participants) { continue }
            var msg = saved
            // The app was closed while it was sending. Nothing goes out until the member taps.
            if msg.sendState == .sending, !PrivateDelivery.isSending(msg.rumorId, from: msg.senderPubkey) {
                msg.sendState = msg.isPending ? .failed : .sent
            }
            msg.reactions.removeAll { MuteRepository.isAppBlocked($0.authorPubkey) }
            if msg.reactions.count < saved.reactions.count {
                hiddenReactions[msg.giftWrapId] = saved.reactions.filter { MuteRepository.isAppBlocked($0.authorPubkey) }
            }
            var arr = conversations[convKey] ?? []
            if arr.contains(where: { $0.id == msg.id }) { continue }
            arr.append(msg)
            conversations[convKey] = arr
            rumorIndex[msg.rumorId] = (convKey, msg.id)
        }
        for key in conversations.keys {
            conversations[key]?.sort { $0.createdAt < $1.createdAt }
        }
    }

    // MARK: - Persisted state (UserDefaults, scoped by active pubkey)

    private var lastReadKey: String { "dm_last_read_\(activePubkey)" }
    private var latestWrapKey: String { "dm_latest_wrap_ts_\(activePubkey)" }

    var lastReadTimestamp: Int {
        get { UserDefaults.standard.integer(forKey: lastReadKey) }
        set { UserDefaults.standard.set(newValue, forKey: lastReadKey) }
    }

    var latestWrapTimestamp: Int {
        get { UserDefaults.standard.integer(forKey: latestWrapKey) }
    }

    func markAllRead() {
        let now = Int(Date().timeIntervalSince1970)
        lastReadTimestamp = now
    }

    var hasUnread: Bool {
        let last = lastReadTimestamp
        return conversations.values.contains { msgs in
            (msgs.last?.createdAt ?? 0) > last
        }
    }

    private func bumpLatestWrapTs(_ ts: Int) {
        if ts > latestWrapTimestamp {
            UserDefaults.standard.set(ts, forKey: latestWrapKey)
        }
    }
}
