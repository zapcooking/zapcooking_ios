import Foundation
import Observation
import CoreGraphics
import SwiftUI
import PhotosUI

@Observable
@MainActor
final class ComposeViewModel {
    let keypair: Keypair
    /// The account that will sign and publish the post. Defaults to `keypair`
    /// but can be changed mid-compose without affecting the globally active account.
    var signingKeypair: Keypair
    /// Mode is mutable because loading a draft can switch a `.new` composer into
    /// a `.reply` based on the draft's reconstructed `e`/`p` tags.
    var mode: ComposeMode

    // MARK: - Editable state

    var content: String = ""
    var galleryMode: Bool = false
    var explicit: Bool = false {
        didSet {
            guard explicit != oldValue else { return }
            explicitChangedAt = NostrClock.now() * 1_000
            if !explicit { explicitReason = "" }
        }
    }
    /// The words of the content warning, from a draft made in another app.
    @ObservationIgnored private(set) var explicitReason = ""
    /// When the flag was last set or cleared, in milliseconds. Drafts keep it:
    /// of two devices' choices, the later one stands.
    @ObservationIgnored private var explicitChangedAt = 0
    /// The opened draft's tags that this composer has no control for.
    @ObservationIgnored private(set) var carriedTags: [[String]] = []
    /// Settings → Proof of Work decides; there is no per-post control any
    /// more (the composer's shield was inherited Wisp chrome nobody could
    /// name, and note PoW now defaults off).
    var powEnabled: Bool = PowPreferences.snapshot().noteEnabled
    /// True when the user has toggled "Private" in a reply composer. Routes
    /// publish through `PrivateReplyPublisher` (NIP-17 gift wrap) instead of
    /// the public kind-1 pipeline. Only meaningful in `.reply` mode — the
    /// view hides the toggle in `.new` / `.quote`.
    var isPrivate: Bool = false
    /// True when the parent of a reply is itself private — the toggle is then
    /// pre-set to ON and the user can't toggle it off (turning the chain
    /// public mid-thread would leak the rumor id into a public kind-1).
    var isPrivateLocked: Bool = false

    var attachments: [ComposeAttachment] = []
    var mentions: [InsertedMention] = []
    var hashtags: [String] = []
    /// Tappable hashtag suggestions under the editor (the OnlyFood
    /// composer: `OnlyFoodCompose.suggestedTags`). Empty for every other
    /// composer. Non-empty also switches on the no-food-tag publish confirm.
    let suggestedHashtags: [String]

    // MARK: - Poll state (NIP-88 / NIP-69)

    var pollEnabled: Bool = false
    var pollOptions: [String] = ["", ""]
    var pollType: Nip88.PollType = .singlechoice
    var isZapPoll: Bool = false
    var zapPollMinSats: Int? = nil
    var zapPollMaxSats: Int? = nil
    var pollEndsAt: Int? = nil
    /// Poll duration UI state, kept here rather than as `@State` in
    /// `PollOptionsEditor`: the editor is mounted only while `pollEnabled`,
    /// so view-local state died every time the poll was toggled off and on
    /// and the user's ∞ / 7d / custom choice silently became a one-day poll
    /// again. Preset `nil` with `pollDurationIsCustom == false` is ∞.
    var pollDurationPreset: PollDurationPreset? = .oneDay
    var pollDurationIsCustom = false
    /// A length from an opened draft that isn't one of the presets, in seconds.
    var pollOtherLength: Int?
    /// ∞ was tapped while `pollOtherLength` is on offer.
    var pollIsOpenEnded = false

    /// How long the poll stays open once posted; nil for ∞ or a picked date.
    var pollLength: Int? {
        if pollDurationIsCustom { return nil }
        if let pollDurationPreset { return Int(pollDurationPreset.seconds) }
        return pollIsOpenEnded ? nil : pollOtherLength
    }

    var hasPollOptions: Bool {
        pollEnabled && pollOptions.contains { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }
    var pollCustomEndDate = Date().addingTimeInterval(24 * 3_600)

    // MARK: - Autocomplete state

    var mentionQuery: String?
    var mentionCandidates: [MentionCandidate] = []
    /// True while the NIP-50 relay lookup is in flight after the local
    /// search has returned (no follows match). The view surfaces a
    /// "Searching…" row so the user can tell the popup is working on
    /// something rather than assuming the autocomplete is broken — relay
    /// queries take 1-3 s vs the instant follows search.
    var isMentionSearchingRemote: Bool = false
    var emojiQuery: String?
    var emojiCandidates: [CustomEmoji] = []

    // MARK: - Publish lifecycle

    var isPublishing: Bool = false
    var isMining: Bool = false
    var miningAttempts: Int = 0
    var uploadProgress: String?
    var countdownSeconds: Int?
    var countdownTotalSeconds: Int = 10
    var countdownStartedAt: Date?
    var lastError: String?
    var publishedEventId: String?

    // MARK: - Drafts & scheduling

    /// Set when the composer is opened from an existing draft. Reused on
    /// subsequent saves so the same `d` tag updates the same draft.
    var currentDraftId: String?
    /// The saved draft that the text restored from the local autosave belongs
    /// to. Saving again updates that draft and posting deletes it. Without it,
    /// every close of a restored composer saved one more copy, and posting left
    /// the draft in the list.
    @ObservationIgnored private(set) var autosaveDraftId: String?
    /// The autosave's contents as last saved to that draft, and when.
    @ObservationIgnored private var savedAutosave: NSDictionary?
    @ObservationIgnored private var autosaveSavedAt = 0
    /// When the opened draft was last saved.
    @ObservationIgnored private var openedDraftSavedAt = 0
    @ObservationIgnored private var openedDraftKind: Int?
    /// The relays' version that the opened or restored draft was made from.
    @ObservationIgnored private var draftBase = 0
    /// The opened draft as it was, to tell whether anything changed. Nil when it
    /// was opened before a relay had it, so that closing it saves it.
    @ObservationIgnored private var openedDraftKey: [String]?
    /// Kept between tries, so saving twice at once can't make two drafts.
    @ObservationIgnored private var newDraftId = Nip37.newDraftId()
    /// Older copies of the opened draft (`Nip37.Draft.olderCopies`).
    @ObservationIgnored private var olderCopies: [Nip37.Draft.Ref] = []
    /// Test seam.
    @ObservationIgnored var draftRelays = DraftRelays.live
    /// When non-nil, publish goes to the scheduler API (`ScheduleApi`) with
    /// this as the event's `created_at`.
    var scheduleAt: Date?
    /// Set when the composer removed a schedule time on its own (the saved
    /// time had passed, or the reply was made private), so the person is told
    /// rather than left to find out when Publish posts straight away.
    var scheduleNotice: String?
    /// Test seam; nil means `ScheduleSubmitter.live`.
    @ObservationIgnored var scheduleSubmitter: (any ScheduleSubmitting)?
    /// The signed event of a schedule attempt whose request failed around it.
    /// Sent again as is if the same post is retried: a re-signed event has a
    /// new id and would be scheduled twice.
    @ObservationIgnored private var heldScheduledEvent: NostrEvent?

    /// Replies to a recipe go out as comments on it. Settable for tests.
    @ObservationIgnored var recipeComments = FeatureFlags.recipeCommentsEnabled
    @ObservationIgnored let commentSender = RecipeCommentSender()
    /// The article at an address, if it's on this phone. Settable for tests.
    @ObservationIgnored var storedArticle: (_ author: String, _ dTag: String) async -> NostrEvent? = {
        await EventStore.shared.loadAddressable(kind: RecipeParser.recipeKind, author: $0, dTag: $1)
    }

    static let scheduleTimePassedNotice =
        "The time you picked for this post has passed, so it's no longer scheduled. Pick a new time, or post it now."
    static let scheduleClearedForPrivateNotice =
        "Private replies can't be scheduled, so the scheduled time was removed."
    static let privateScheduleConflictMessage =
        "Private replies can't be scheduled. Remove the scheduled time, or turn off Private."
    static let pollClosesBeforePublishMessage = ScheduleFailure.pollClosesBeforePublish.message
    /// Set after a successful `saveDraft()` — UI uses this to dismiss.
    var draftSaved: Bool = false
    /// True once the user has explicitly chosen to discard via the Cancel dialog.
    /// Suppresses the auto-save-on-disappear path.
    var explicitlyDiscarded: Bool = false

    var scheduleEnabled: Bool { scheduleAt != nil }
    /// True when there is text/content the user might lose if the sheet is dismissed.
    /// Counts uploaded attachments too — picking an image and swipe-dismissing should
    /// still autosave the draft even if the user hasn't typed anything yet.
    var hasUnsavedContent: Bool {
        if !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return true }
        return hasPollOptions || attachments.contains { $0.url != nil }
    }

    // MARK: - Private

    /// Resolved public `wss://` relay hints passed into `buildBaseTags` when
    /// saving a draft or publishing.
    struct ResolvedTagHints: Equatable {
        var parentHint: String = ""
        var rootHint: String? = nil
        var quoteHint: String = ""
    }

    @ObservationIgnored private var restoredParentRelayHint: String?
    @ObservationIgnored private var restoredRootRelayHint: String?
    @ObservationIgnored private var restoredQuoteRelayHint: String?
    @ObservationIgnored private var blossomServers: [String] = [BlossomServerList.defaultServer]
    @ObservationIgnored private var blossomLoaded = false
    @ObservationIgnored private var countdownTask: Task<Void, Never>?
    @ObservationIgnored private var publishContinuation: CheckedContinuation<Void, Never>?
    @ObservationIgnored private var mineTask: Task<Void, Never>?
    /// Debounce handle for social-preview cache warming. Cancelled and
    /// recreated on each content change so a URL typed character by
    /// character doesn't fan out a fetch for every partial fragment.
    @ObservationIgnored private var socialPreviewPrefetchTask: Task<Void, Never>?
    @ObservationIgnored private var autosaveTask: Task<Void, Never>?
    private var powDifficulty: Int { PowPreferences.shared.noteDifficulty }

    /// Track mention triggers via a sentinel index into the content string. When the
    /// `@` signal is active this is the UTF-16 offset of the `@` character.
    @ObservationIgnored private var mentionStartUtf16: Int?
    @ObservationIgnored private var mentionEndUtf16: Int?
    @ObservationIgnored private var emojiStartUtf16: Int?
    @ObservationIgnored private var mentionRemoteTask: Task<Void, Never>?

    // MARK: - Init

    init(keypair: Keypair, mode: ComposeMode = .new, initialText: String = "", suggestedHashtags: [String] = []) {
        self.keypair = keypair
        self.signingKeypair = keypair
        self.mode = mode
        self.suggestedHashtags = suggestedHashtags
        // If we're composing a reply to a rumor the user already has marked
        // private, force the privacy toggle on and lock it. This keeps the
        // whole chain encrypted — a public reply mid-chain would leak the
        // rumor id into a publicly indexed kind-1 event.
        if case .reply(let parent, _) = mode,
           PrivateInteractionStore.shared.contains(parent.id) {
            isPrivate = true
            isPrivateLocked = true
        }
        // Reply / quote drafts are keyed per-parent so closing a half-typed reply
        // and reopening the same parent restores the body. The quote URI is still
        // spliced at publish time, and reply context still lives in tags — only
        // the editor body is restored.
        loadLocalAutosave()
        applyInitialText(initialText)
        // Derive the hashtag chips / `t` tags from whatever the editor opens
        // with. Before this, a restored autosave or a pre-seeded body only
        // recomputed on the next keystroke, so publishing it untouched lost
        // its `t` tags (harmless for a bolt11 seed; fatal for `#foodstr`).
        recomputeHashtags()
    }

    /// Merge caller-supplied seed text (share extension, wallet invoice,
    /// OnlyFood `#foodstr`) with the restored local autosave instead of
    /// overwriting it. Pre-existing bug: `initialText` used to replace the
    /// restored body outright, so opening a seeded composer silently
    /// discarded an unsent draft. Seed into an empty body as-is; append it
    /// below a non-empty one unless the body already contains it. The
    /// restored draft is kept **verbatim** — only enough newlines are added
    /// to put the seed on its own paragraph.
    private func applyInitialText(_ initialText: String) {
        guard !initialText.isEmpty else { return }
        if content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            content = initialText
            return
        }
        let seed = initialText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !seed.isEmpty, !content.contains(seed) else { return }
        let trailingNewlines = content.reversed().prefix { $0 == "\n" }.count
        let separator = String(repeating: "\n", count: max(0, 2 - trailingNewlines))
        content += separator + seed
    }

    // MARK: - Local autosave (instant restore on reopen)

    /// Per-pubkey, per-mode UserDefaults bucket. Reply and quote drafts are keyed
    /// by the parent / quoted event id so each conversation has its own slot.
    private var autosaveKey: String {
        // Local autosave is a "I closed the composer by accident, give
        // me back my text" recovery mechanism — it belongs to the
        // human at the device (the logged-in `keypair`), not to the
        // temporary signing identity. Switching the per-compose signer
        // doesn't move the draft. The NIP-37 published draft variant
        // below DOES use `signingKeypair` because that draft represents
        // a relay-side artifact attributable to whoever will sign the
        // final post.
        switch mode {
        case .new:
            return "compose_autosave_new_\(keypair.pubkey)"
        case .reply(let parent, _):
            return "compose_autosave_reply_\(keypair.pubkey)_\(parent.id)"
        case .quote(let event):
            return "compose_autosave_quote_\(keypair.pubkey)_\(event.id)"
        }
    }

    func writeLocalAutosave() {
        // An opened draft has its own place: the composer's autosave is another post.
        if let currentDraftId { return keepEdits(of: currentDraftId) }
        // Private replies never persist a local draft. The buffer disappears on
        // sheet dismissal — sending a private reply later means retyping. The
        // alternative (a UserDefaults bucket holding the intended-private body)
        // would survive cleartext on disk, which violates the privacy intent.
        if isPrivate { return }
        guard let payload = autosavePayload() else {
            UserDefaults.standard.removeObject(forKey: autosaveKey)
            // Emptied: what is typed next is another post, not the saved draft.
            unlinkAutosave()
            return
        }
        UserDefaults.standard.set(payload, forKey: autosaveKey)
    }

    /// Hold what was typed into an opened draft until it is saved. Closing the
    /// app, or a save no relay took, used to lose it.
    private func keepEdits(of dTag: String) {
        // Never a private reply: this is readable text on the phone.
        guard !isPrivate else { return }
        guard !isAlreadySaved, let draft = draftForSave(dTag, relayHints: nil) else {
            // Back to how it was, or emptied: the saved version stands.
            WaitingDrafts.remove(dTag, from: [.edits], signingKeypair.pubkey)
            return
        }
        WaitingDrafts.keep(
            .init(dTag: dTag, kind: draft.innerKind, content: draft.content, tags: draft.tags,
                  createdAt: draft.createdAt, base: draft.base ?? 0),
            on: .edits, signingKeypair.pubkey
        )
    }

    /// Snapshot of the composer handed to `PostPublisher` at publish time. If the
    /// post is rejected by every relay — or the user stops mining — the publisher
    /// writes this back to `autosaveKey`, so the text the composer cleared on
    /// hand-off comes back the next time the composer opens.
    ///
    /// Same exclusions as `writeLocalAutosave`: a draft-backed composer already
    /// has its NIP-37 draft on relays (the publisher only deletes it on success),
    /// and a private reply must never touch disk in cleartext.
    ///
    /// Carries exactly what the autosave format carries — body, uploaded
    /// attachments, mentions, NSFW / PoW toggles. Poll structure and gallery mode
    /// aren't part of that format; those ride on the pill's Retry instead, which
    /// replays the fully prepared event rather than the composer state.
    func autosaveRestoreSnapshot() -> ComposeAutosaveSnapshot? {
        guard currentDraftId == nil, !isPrivate, let payload = autosavePayload() else { return nil }
        return ComposeAutosaveSnapshot(payload: payload)
    }

    /// The composer state `loadLocalAutosave` knows how to read back. nil when
    /// there's nothing worth keeping — no text and no uploaded attachments.
    private func autosavePayload() -> [String: Any]? {
        let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
        let uploaded = attachments.filter { $0.url != nil }
        guard !trimmed.isEmpty || !uploaded.isEmpty else { return nil }
        var payload: [String: Any] = [
            "content": content,
            "explicit": explicit,
            "powEnabled": powEnabled
        ]
        if let ts = scheduleAt?.timeIntervalSince1970 {
            payload["scheduleAt"] = ts
        }
        let mentionDicts: [[String: String]] = mentions.map { ["displayName": $0.displayName, "pubkey": $0.pubkey] }
        if !mentionDicts.isEmpty {
            payload["mentions"] = mentionDicts
        }
        let attachmentDicts: [[String: Any]] = uploaded.map { a in
            var d: [String: Any] = [
                "url": a.url ?? "",
                "mime": a.mime,
                "dimW": a.dim.width,
                "dimH": a.dim.height
            ]
            if let h = a.sha256Hex { d["sha256"] = h }
            if let s = a.durationSec { d["duration"] = s }
            if let alt = a.trimmedAltText { d["alt"] = alt }
            return d
        }
        if !attachmentDicts.isEmpty {
            payload["attachments"] = attachmentDicts
        }
        if let autosaveDraftId {
            let changed = savedAutosave.map { !$0.isEqual(to: payload) } ?? true
            payload["draftId"] = autosaveDraftId
            payload["draftSavedAt"] = autosaveSavedAt
            if changed { payload["draftChanged"] = true }
        }
        return payload
    }

    // MARK: - The autosave's saved draft

    /// The `d` tag to save under: the opened draft's, else the one the restored
    /// autosave was saved as, else a new one. An autosave belongs to the active
    /// account, so signing as another account starts a new draft.
    func draftIdForSave() -> String {
        currentDraftId ?? (signingKeypair.pubkey == keypair.pubkey ? autosaveDraftId : nil) ?? newDraftId
    }

    /// Restored from a saved draft and not changed since: saving it again would
    /// only risk replacing a newer version from another device.
    var isAlreadySaved: Bool {
        if let currentDraftId {
            return openedDraftKey != nil && openedDraftKey == draftForSave(currentDraftId, relayHints: nil).map(Nip37.copyKey)
        }
        guard currentDraftId == nil, autosaveDraftId != nil, let payload = autosavePayload() else { return false }
        return payload["draftChanged"] == nil
    }

    private func linkAutosave(toDraft dTag: String, savedAt: Int) {
        guard !isPrivate, signingKeypair.pubkey == keypair.pubkey else { return }
        autosaveTask?.cancel()
        let before = autosavePayload()
        markAutosaveSaved(as: dTag, savedAt: savedAt)
        // The save took a moment. A post started in a new composer meanwhile
        // has the slot now, and one that was sent or discarded has emptied it.
        guard let before, let payload = autosavePayload(),
              (UserDefaults.standard.dictionary(forKey: autosaveKey) as NSDictionary?)?.isEqual(to: before) == true
        else { return }
        UserDefaults.standard.set(payload, forKey: autosaveKey)
    }

    private func markAutosaveSaved(as dTag: String, savedAt: Int) {
        autosaveDraftId = nil
        savedAutosave = autosavePayload().map { $0 as NSDictionary }
        autosaveDraftId = dTag
        autosaveSavedAt = savedAt
    }

    private func unlinkAutosave() {
        autosaveDraftId = nil
        autosaveSavedAt = 0
        savedAutosave = nil
    }

    /// Remove the account's autosaves of these drafts, which were deleted.
    static func forgetAutosave(draftIds: Set<String>, pubkey: String, defaults: UserDefaults = .standard) {
        for (key, payload) in autosaves(pubkey: pubkey, defaults: defaults) {
            guard let id = payload["draftId"] as? String, draftIds.contains(id) else { continue }
            defaults.removeObject(forKey: key)
        }
    }

    /// Drop the account's autosaves of drafts that have a newer version, from
    /// here or another device: restored, one would replace the newer text with
    /// the old. One with changes that were never saved is kept as a post of its
    /// own.
    static func forgetOutdatedAutosaves(newest: [String: Int], pubkey: String, defaults: UserDefaults = .standard) {
        for (key, payload) in autosaves(pubkey: pubkey, defaults: defaults) {
            guard let id = payload["draftId"] as? String, let changedAt = newest[id],
                  changedAt > payload["draftSavedAt"] as? Int ?? 0 else { continue }
            if payload["draftChanged"] == nil {
                defaults.removeObject(forKey: key)
            } else {
                defaults.set(payload.filter { !$0.key.hasPrefix("draft") }, forKey: key)
            }
        }
    }

    /// The save that these autosaves are of is under another `d` tag now.
    static func moveAutosave(from dTag: String, savedAt: Int, to new: String, pubkey: String, defaults: UserDefaults = .standard) {
        for (key, payload) in autosaves(pubkey: pubkey, defaults: defaults)
        where payload["draftId"] as? String == dTag && payload["draftSavedAt"] as? Int == savedAt {
            defaults.set(payload.merging(["draftId": new]) { $1 }, forKey: key)
        }
    }

    private static func autosaves(pubkey: String, defaults: UserDefaults) -> [(key: String, payload: [String: Any])] {
        ["new", "reply", "quote"].flatMap { mode in
            defaults.dictionaryRepresentation().filter { $0.key.hasPrefix("compose_autosave_\(mode)_\(pubkey)") }
        }.compactMap { key, value in (value as? [String: Any]).map { (key, $0) } }
    }

    /// Debounced entry point for the per-keystroke autosave triggers. The
    /// compose `TextEditor` binds through a custom `Binding`; running the
    /// `UserDefaults` serialization synchronously inside the keystroke commit
    /// transaction destabilises the editor and leaves a phantom caret on the
    /// previously typed word. Coalescing the write off the keystroke avoids it.
    func scheduleLocalAutosave() {
        autosaveTask?.cancel()
        autosaveTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled else { return }
            self?.writeLocalAutosave()
        }
    }

    /// Cancel any pending debounced write and persist immediately. Called from
    /// the view's `onDisappear` so a swipe-dismiss right after the last
    /// keystroke still flushes the autosave bucket for the reopen path.
    func flushLocalAutosave() {
        autosaveTask?.cancel()
        autosaveTask = nil
        writeLocalAutosave()
    }

    func clearLocalAutosave() {
        autosaveTask?.cancel()
        autosaveTask = nil
        // With a draft open, the autosave holds some other unsent post, unless
        // it is this draft's.
        if let currentDraftId {
            Self.forgetAutosave(draftIds: [currentDraftId], pubkey: keypair.pubkey)
            WaitingDrafts.remove(currentDraftId, from: [.edits], signingKeypair.pubkey)
            return
        }
        UserDefaults.standard.removeObject(forKey: autosaveKey)
    }

    /// Empty the autosave as the post is handed to `PostPublisher`. An opened
    /// draft's edits stay: the draft is deleted once the post is out, and if it
    /// doesn't get out they are still there.
    func clearForHandOff() {
        clearLocalAutosave()
        if let currentDraftId { keepEdits(of: currentDraftId) }
    }

    /// Drop the pending debounced write without touching the bucket. Used on
    /// dismissal after a post has been handed to `PostPublisher`: the publisher
    /// owns that key from then on and may already have restored the draft into
    /// it after a rejection, so the sheet must not clear it on its way out — but
    /// a late debounce firing would fight the publisher just as badly.
    func cancelPendingAutosave() {
        autosaveTask?.cancel()
        autosaveTask = nil
    }

    private func loadLocalAutosave() {
        guard let payload = UserDefaults.standard.dictionary(forKey: autosaveKey) else { return }
        let saved = payload["content"] as? String ?? ""
        let restored: [ComposeAttachment] = (payload["attachments"] as? [[String: Any]] ?? []).compactMap { d in
            guard let url = d["url"] as? String, !url.isEmpty else { return nil }
            let mime = d["mime"] as? String ?? "image/jpeg"
            let w = d["dimW"] as? Double ?? 0
            let h = d["dimH"] as? Double ?? 0
            return ComposeAttachment(
                id: UUID(),
                url: url,
                mime: mime,
                dim: CGSize(width: w, height: h),
                durationSec: d["duration"] as? Int,
                sha256Hex: d["sha256"] as? String,
                localBytes: nil,
                altText: d["alt"] as? String,
            )
        }
        let restoredMentions: [InsertedMention] = (payload["mentions"] as? [[String: String]] ?? []).compactMap { d in
            guard let dn = d["displayName"], let pk = d["pubkey"] else { return nil }
            return InsertedMention(displayName: dn, pubkey: pk)
        }
        guard !saved.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !restored.isEmpty else { return }
        // An autosave written before attachments became slots can carry a
        // URL in the text as well as in the array; publishing would append
        // it a second time. Only a boundary occurrence (the URL alone on
        // its line) counts as machine-written — a URL inside a sentence is
        // authored prose and survives. The untouched restore stays
        // verbatim (indentation, trailing newlines and all); only a strip
        // that removed lines earns the trailing-blank cleanup.
        let restoredUrls = restored.compactMap(\.url)
        let stripped = AttachmentModel.stripBoundaryAttachmentLines(content: saved, urls: restoredUrls)
        content = stripped == saved ? saved : Self.trimTrailingBlankLines(stripped)
        attachments = restored
        mentions = restoredMentions
        explicit = payload["explicit"] as? Bool ?? false
        // The per-post override; an autosave without it keeps the Settings default.
        if let pow = payload["powEnabled"] as? Bool { powEnabled = pow }
        if let ts = payload["scheduleAt"] as? TimeInterval {
            restoreSchedule(savedAt: ts)
        }
        if let id = payload["draftId"] as? String {
            let savedAt = payload["draftSavedAt"] as? Int ?? 0
            draftBase = WaitingDrafts.entries(.saves, keypair.pubkey)[id]?.base ?? savedAt
            if payload["draftChanged"] == nil {
                markAutosaveSaved(as: id, savedAt: savedAt)
            } else {
                autosaveDraftId = id
                autosaveSavedAt = savedAt
            }
        }
    }

    /// Put a saved schedule time back, unless it can no longer be used: it
    /// has passed, or is too close for `ScheduleApi.sign` to accept. Then the
    /// time is dropped and the composer says so, instead of failing at submit.
    private func restoreSchedule(savedAt ts: TimeInterval, now: Int = NostrClock.now()) {
        guard !isPrivate else { return }
        if Int(ts) > now + ScheduleApi.signMinLeadSeconds {
            scheduleAt = Date(timeIntervalSince1970: ts)
        } else {
            scheduleAt = nil
            scheduleNotice = Self.scheduleTimePassedNotice
        }
    }

    // MARK: - Account selection

    /// All saved accounts that can sign (excludes watch-only).
    var availableSigningAccounts: [Keypair] {
        NostrKey.accounts()
            .filter { !NostrKey.isWatchOnly(pubkey: $0) }
            .compactMap { NostrKey.loadAccount(pubkey: $0) }
    }

    /// Switch the signing identity for this compose session without affecting
    /// the globally active account. Blossom server list is refreshed for the
    /// new account; current editor text is preserved.
    func switchSigningAccount(_ newKeypair: Keypair) {
        signingKeypair = newKeypair
        blossomServers = BlossomServerList.cached(for: newKeypair.pubkey)
        Task { [pubkey = newKeypair.pubkey] in
            let fresh = await BlossomServerList.refresh(for: pubkey)
            await MainActor.run { self.blossomServers = fresh }
        }
        // Profiles for secondary accounts may not be in the in-memory
        // cache yet — kick a fetch so the header avatar / display name
        // resolve instead of falling back to person.fill + short-npub.
        Task { [pubkey = newKeypair.pubkey] in
            _ = await ProfileRepository.shared.ensure([pubkey])
        }
    }

    // MARK: - Lifecycle

    func start() async {
        if !blossomLoaded {
            blossomServers = BlossomServerList.cached(for: signingKeypair.pubkey)
            blossomLoaded = true
            // Refresh in the background; first composer open after install hits the network.
            Task { [pubkey = signingKeypair.pubkey] in
                let fresh = await BlossomServerList.refresh(for: pubkey)
                await MainActor.run { self.blossomServers = fresh }
            }
        }
        Task { await EmojiRepository.shared.refresh(for: keypair.pubkey) }
        // Pre-warm follow profiles so @-mention search can match by name
        // even for follows whose kind-0 hasn't been pulled in by the feed
        // path yet. Without this, MentionSearch falls through to the npub
        // fallback for unloaded follows and can't match user-typed names.
        let follows = FollowsCache.shared.follows(for: keypair.pubkey)
        if !follows.isEmpty {
            Task { _ = await ProfileRepository.shared.ensure(follows) }
        }
        // Pre-warm profiles for every signable account so the composer
        // avatar (and the account-picker menu) show the right name +
        // picture from the moment the composer opens — instead of
        // falling through to the npub placeholder for accounts whose
        // kind-0 hasn't landed in this install yet.
        let signers = availableSigningAccounts.map(\.pubkey)
        if !signers.isEmpty {
            Task { _ = await ProfileRepository.shared.ensure(signers) }
        }
        // Default mention popup state: empty until the user types `@`.
    }

    // MARK: - Toggles

    func toggleGallery() {
        guard mode.allowsGalleryToggle else { return }
        galleryMode.toggle()
        if galleryMode { pollEnabled = false }
    }

    func toggleNsfw() { explicit.toggle() }

    /// Per-compose Proof of Work: seeded from the Settings default
    /// (`PowPreferences.snapshot().noteEnabled`), toggled here for this post
    /// only — the difficulty always comes from settings.
    func togglePow() { powEnabled.toggle() }
    /// Toggle the "Private" reply state. No-op when locked (replying to a
    /// rumor that's already private) — the chain stays encrypted end-to-end.
    func togglePrivate() {
        // Not while a public comment is on its way out.
        guard !isPrivateLocked, !isCommentInFlight else { return }
        isPrivate.toggle()
        // What was typed so far may be saved already. It would come back as a public
        // reply the next time this composer opens.
        if isPrivate { clearLocalAutosave() } else { scheduleLocalAutosave() }
        // A private reply is sent now or not at all: the scheduler takes no
        // gift wraps. A time left set would be silently ignored, so it goes,
        // and the composer says so.
        if isPrivate, scheduleAt != nil {
            scheduleAt = nil
            scheduleNotice = Self.scheduleClearedForPrivateNotice
        }
    }

    // MARK: - Poll mutation

    func togglePoll() {
        guard mode.allowsPollToggle else { return }
        pollEnabled.toggle()
        if pollEnabled { galleryMode = false }
    }

    func updatePollOption(at index: Int, _ text: String) {
        guard pollOptions.indices.contains(index) else { return }
        pollOptions[index] = text
    }

    func addPollOption() {
        guard pollOptions.count < 10 else { return }
        pollOptions.append("")
    }

    func removePollOption(at index: Int) {
        guard pollOptions.count > 2, pollOptions.indices.contains(index) else { return }
        pollOptions.remove(at: index)
    }

    func togglePollType() {
        pollType = (pollType == .singlechoice) ? .multiplechoice : .singlechoice
    }

    func toggleZapPoll() {
        isZapPoll.toggle()
        // Zap polls are always single-choice (Android forces this).
        if isZapPoll { pollType = .singlechoice }
    }

    func setPollEndsAt(_ ts: Int?) {
        pollEndsAt = ts
    }

    // MARK: - Content mutation

    /// Called from the SwiftUI text-field binding. Re-derives mention/emoji/hashtag state.
    func updateContent(_ new: String) {
        // Auto-prefix bare bech32 (`nevent1...`, `note1...`, `nprofile1...`, `npub1...`) with `nostr:`.
        let prefixed = Self.autoPrefixBareBech32(new)
        if prefixed != content {
            content = prefixed
        } else {
            content = new
        }
        // A "Keep it as text" refusal expires when its line does: a URL
        // with no live candidate line clears its refusal, so pasting it
        // afresh later asks again.
        dismissedOfferUrls.formIntersection(Set(AttachmentModel.attachableUrlCandidates(content)))
        // Rehydrate `nostr:nprofile1...` / `nostr:npub1...` pastes into the
        // `@displayName + mentions[]` form so they render as pills. Cheap
        // guard avoids the regex on every keystroke; only runs when a paste
        // actually introduces the URI form.
        if content.contains("nostr:") {
            rehydrateMentionsFromContent()
        }
        recomputeHashtags()
    }

    /// Insert text at the cursor (delegated by the view via a coordinator that knows the
    /// caret). For simplicity v1 appends at end if cursor unknown.
    func append(_ text: String) {
        content += text
        dismissedOfferUrls.formIntersection(Set(AttachmentModel.attachableUrlCandidates(content)))
        recomputeHashtags()
    }

    // MARK: - Mentions

    /// Caller (the view) reports the substring after `@` and the offset of the `@` itself.
    /// Pass `nil` to dismiss the popup.
    func updateMentionTrigger(query: String?, atOffsetUtf16: Int?, endUtf16: Int? = nil) {
        mentionStartUtf16 = atOffsetUtf16
        mentionEndUtf16 = endUtf16
        mentionQuery = query
        mentionRemoteTask?.cancel()
        guard let query else {
            mentionCandidates = []
            isMentionSearchingRemote = false
            return
        }
        mentionCandidates = MentionSearch.search(query: query, currentUserPubkey: keypair.pubkey)
        // Only fire the relay fallback when the query is long enough to
        // disambiguate and not yet served locally. `searchRemote` itself
        // gates on `.count >= 2`, but checking here too avoids spinning
        // up the loading spinner for `@s` only to clear it instantly.
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 2 else {
            isMentionSearchingRemote = false
            return
        }
        // Surface a "Searching…" row so the user can tell the popup is
        // working on something — relay queries take 1-3 s vs the instant
        // follows search and look broken without an affordance.
        isMentionSearchingRemote = true
        // The local pass is follows-only and only sees cached kind-0s, so an
        // account the author doesn't follow yet (e.g. a fresh handle typed
        // from memory) never appears. Fall back to a NIP-50 relay lookup,
        // debounced so we don't fire a query per keystroke and guarded
        // against staleness so a slow reply can't replace a newer query's
        // results. 200 ms gives a typical typist time to add one more
        // letter without firing two relay queries.
        let pubkey = keypair.pubkey
        mentionRemoteTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(200))
            guard !Task.isCancelled, let self, self.mentionQuery == query else { return }
            let existing = Set(self.mentionCandidates.map(\.pubkey))
            let remote = await MentionSearch.searchRemote(
                query: query,
                currentUserPubkey: pubkey,
                excluding: existing
            )
            guard !Task.isCancelled, self.mentionQuery == query else { return }
            self.isMentionSearchingRemote = false
            guard !remote.isEmpty else { return }
            let known = Set(self.mentionCandidates.map(\.pubkey))
            self.mentionCandidates.append(contentsOf: remote.filter { !known.contains($0.pubkey) })
        }
    }

    func selectMention(_ candidate: MentionCandidate) {
        guard let startOffset = mentionStartUtf16 else { return }
        let displayName = sanitizeDisplayName(candidate.name)
        let view = content.utf16
        guard startOffset >= 0, startOffset <= view.count else { return }
        let startIdx = view.index(view.startIndex, offsetBy: startOffset)
        // Replace from `@` to end of current word (we use end-of-string as the cursor proxy
        // when the view doesn't tell us otherwise — close enough for v1).
        let replacement = "@\(displayName) "
        let prefix = String(view[..<startIdx])!
        let _ = replacement
        let _ = prefix
        // Actual replacement: replace from `startIdx` to end of the buffer back to where
        // the user's cursor is. We approximate by replacing up to the next whitespace
        // or end of string.
        let s = content
        guard let stringStart = s.utf16.index(s.utf16.startIndex, offsetBy: startOffset, limitedBy: s.utf16.endIndex),
              let stringStartIdx = String.Index(stringStart, within: s) else { return }
        // Use the stored cursor position as the replacement end when available
        // (handles multi-word queries with spaces). Fall back to forward-scanning
        // for callers that don't supply endUtf16.
        var end: String.Index
        if let endOffset = mentionEndUtf16,
           let endUtf16Idx = s.utf16.index(s.utf16.startIndex, offsetBy: endOffset, limitedBy: s.utf16.endIndex),
           let endIdx = String.Index(endUtf16Idx, within: s),
           endIdx >= stringStartIdx {
            end = endIdx
        } else {
            end = stringStartIdx
            while end < s.endIndex, !s[end].isMentionTokenBreak { end = s.index(after: end) }
        }
        var newContent = s
        newContent.replaceSubrange(stringStartIdx..<end, with: "@\(displayName) ")
        content = newContent
        mentions.append(InsertedMention(displayName: displayName, pubkey: candidate.pubkey))
        mentionRemoteTask?.cancel()
        mentionQuery = nil
        mentionCandidates = []
        isMentionSearchingRemote = false
        mentionStartUtf16 = nil
        mentionEndUtf16 = nil
        recomputeHashtags()
    }

    // MARK: - Emoji

    func updateEmojiTrigger(query: String?, atOffsetUtf16: Int?) {
        emojiStartUtf16 = atOffsetUtf16
        emojiQuery = query
        if let query {
            emojiCandidates = EmojiRepository.shared.search(query: query)
        } else {
            emojiCandidates = []
        }
    }

    func selectEmoji(_ emoji: CustomEmoji) {
        guard let startOffset = emojiStartUtf16 else { return }
        content = EmojiShortcode.insert(emoji.shortcode, into: content, atUtf16: startOffset)
        emojiQuery = nil
        emojiCandidates = []
        emojiStartUtf16 = nil
        recomputeHashtags()
    }

    // MARK: - Media

    /// Pick from `PhotosPickerItem` inputs, decode, compress, and upload to Blossom.
    /// Updates `attachments` and `uploadProgress` as work proceeds.
    func addMedia(items: [PhotosPickerItem]) async {
        guard !items.isEmpty else { return }
        uploadProgress = items.count > 1 ? "Loading \(items.count) items…" : "Loading…"
        defer { if uploadProgress != nil { uploadProgress = nil } }
        let pickResults = await MediaPicker.loadAll(items)
        await uploadPickedMedia(pickResults)
    }

    /// Pick from `NSItemProvider` inputs delivered by `PHPickerViewController`.
    /// Same end-to-end pipeline as `addMedia(items:)`; the only difference is
    /// the loader path. Used by the UIKit `PhotosPickerPresenter` bridge that
    /// avoids SwiftUI's sheet-cascade dismissal bug on compose.
    func addMediaProviders(_ providers: [NSItemProvider]) async {
        guard !providers.isEmpty else { return }
        uploadProgress = providers.count > 1 ? "Loading \(providers.count) items…" : "Loading…"
        defer { if uploadProgress != nil { uploadProgress = nil } }
        let pickResults = await MediaPicker.loadAll(providers: providers)
        await uploadPickedMedia(pickResults)
    }

    private func uploadPickedMedia(_ pickResults: [PickedMedia]) async {
        guard !pickResults.isEmpty else { return }
        let total = pickResults.count
        var uploaded = 0
        for picked in pickResults {
            let pendingId = UUID()
            let pendingMime = picked.mime
            let pendingDim = picked.dim
            var pendingDuration = picked.durationSec
            // For videos `picked.data` is a poster JPEG, not the full clip.
            let thumbBytes: Data? = picked.isVideo ? (picked.data.isEmpty ? nil : picked.data) : picked.data

            let pending = ComposeAttachment(
                id: pendingId,
                url: nil,
                mime: pendingMime,
                dim: pendingDim,
                durationSec: pendingDuration,
                sha256Hex: nil,
                localBytes: thumbBytes
            )
            attachments.append(pending)

            do {
                let prepared: (Data, String, CGSize)
                if picked.isVideo {
                    guard let sourceURL = picked.sourceURL else {
                        attachments.removeAll { $0.id == pendingId }
                        lastError = "Couldn't read picked video."
                        continue
                    }
                    uploadProgress = total > 1
                        ? "Compressing video \(uploaded + 1)/\(total)…"
                        : "Compressing video…"
                    do {
                        let r = try await MediaCompressor.compressVideo(sourceURL: sourceURL)
                        prepared = (r.data, r.mime, r.dim != .zero ? r.dim : pendingDim)
                        if let d = r.durationSec { pendingDuration = d }
                    } catch is VideoLocationCleaner.Uncleanable {
                        attachments.removeAll { $0.id == pendingId }
                        lastError = VideoLocationCleaner.Uncleanable.message
                        continue
                    } catch {
                        attachments.removeAll { $0.id == pendingId }
                        lastError = "Video compression failed: \(error)"
                        continue
                    }
                    uploadProgress = total > 1 ? "Uploading \(uploaded + 1)/\(total)…" : "Uploading…"
                } else {
                    uploadProgress = total > 1 ? "Uploading \(uploaded + 1)/\(total)…" : "Uploading…"
                    let r = try MediaCompressor.compressImage(data: picked.data, mime: pendingMime)
                    prepared = (r.data, r.mime, r.dim)
                }
                let result = try await BlossomClient.upload(
                    bytes: prepared.0,
                    mime: prepared.1,
                    servers: blossomServers,
                    keypair: signingKeypair
                )
                if let idx = attachments.firstIndex(where: { $0.id == pendingId }) {
                    // The ALT chip is live while an upload runs, so whatever
                    // the user saved in that window must survive the
                    // placeholder → uploaded replacement (#137).
                    let savedAlt = attachments[idx].altText
                    attachments[idx] = ComposeAttachment(
                        id: pendingId,
                        url: result.url,
                        mime: prepared.1,
                        dim: prepared.2,
                        durationSec: pendingDuration,
                        sha256Hex: result.sha256Hex,
                        // Keep the video's poster frame after upload: the
                        // remote .mp4 can't be decoded as a still, so these
                        // bytes are the thumbnail for the rest of the
                        // session (sidecar #368). Images clear their bytes —
                        // the URL renders those.
                        localBytes: picked.isVideo ? thumbBytes : nil,
                        altText: savedAlt
                    )
                }
                uploaded += 1
            } catch is PhotoLocationCleaner.Uncleanable {
                attachments.removeAll { $0.id == pendingId }
                lastError = PhotoLocationCleaner.Uncleanable.message
            } catch {
                attachments.removeAll { $0.id == pendingId }
                lastError = "Upload failed: \(error)"
            }
        }
        uploadProgress = nil
    }

    func removeMedia(at offsets: IndexSet) {
        attachments.remove(atOffsets: offsets)
    }

    func removeMedia(id: UUID) {
        attachments.removeAll { $0.id == id }
    }

    /// Reordering is an array splice, not a text transformation. Both
    /// reorder mechanisms — drag & drop on the thumbnails and the arrow
    /// steppers — land here against the same array. The description editor
    /// never needs flushing first: it edits by attachment id, not by
    /// index, so the splice can't move what it's writing to.
    func moveMedia(from source: Int, to destination: Int) {
        guard attachments.indices.contains(source),
              attachments.indices.contains(destination),
              source != destination else { return }
        let moved = attachments.remove(at: source)
        attachments.insert(moved, at: destination)
    }

    /// Land `id` directly before `targetId`. The splice indexes the array
    /// after the source's removal, so a forward move lands one slot short
    /// of the target's original index.
    func moveMedia(id: UUID, before targetId: UUID) {
        guard id != targetId,
              let source = attachments.firstIndex(where: { $0.id == id }),
              let target = attachments.firstIndex(where: { $0.id == targetId }) else { return }
        moveMedia(from: source, to: source < target ? target - 1 : target)
    }

    func moveMedia(id: UUID, earlier: Bool) {
        guard let index = attachments.firstIndex(where: { $0.id == id }) else { return }
        let destination = index + (earlier ? -1 : 1)
        guard attachments.indices.contains(destination) else { return }
        moveMedia(from: index, to: destination)
    }

    /// Alt text hangs off the same slot as the URL, so it follows its
    /// image through a reorder for free. Stored raw; normalized (clamped,
    /// line breaks flattened) at the tag builders in `AttachmentModel`.
    func setAltText(_ text: String, for id: UUID) {
        guard let index = attachments.firstIndex(where: { $0.id == id }) else { return }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        attachments[index].altText = trimmed.isEmpty ? nil : trimmed
        // The view's autosave triggers key off URL changes only; an alt-only
        // edit would otherwise never reach the bucket until some other state
        // changed or the sheet flushed on dismiss.
        scheduleLocalAutosave()
    }

    // MARK: - Paste-attach offers

    /// Offers derive live from the editor text, so consuming (or editing
    /// away) an occurrence retires its offer by itself.
    var attachOffers: [String] {
        AttachmentModel.attachableUrlCandidates(content).filter { !dismissedOfferUrls.contains($0) }
    }

    /// The quiet refusal: hides this URL's offer until its line goes away
    /// (see the pruning in `updateContent`).
    func dismissAttachOffer(_ url: String) {
        dismissedOfferUrls.insert(url)
    }

    /// URLs whose offer the user refused ("Keep it as text"). A refusal is
    /// not a forever no: pruned on every content change, so a URL with no
    /// live candidate line clears its refusal and pasting it afresh later
    /// asks again.
    var dismissedOfferUrls: Set<String> = []

    /// True when `url` still has a consumable pasted occurrence — the
    /// double-tap guard behind `attachUrl`.
    private func hasAttachableOccurrence(_ url: String) -> Bool {
        AttachmentModel.attachableUrlCandidates(content).contains(url)
    }

    /// Convert a pasted bare URL into an attachment slot: the pasted
    /// occurrence leaves the editor text and the URL joins the ordered
    /// slots. The same URL may occupy more than one slot — pasting a link
    /// twice puts it in the note twice, exactly as the text era did; imeta
    /// is deduped per URL at publish. Metadata is fetched in the
    /// background; the slot publishes fine without it.
    func attachUrl(_ url: String) {
        // Only ever converts a pasted occurrence that is still in the text.
        // The offers row updates a frame behind a fast double-tap; without
        // this guard the second tap would add a slot with nothing to
        // consume.
        guard hasAttachableOccurrence(url) else { return }
        let id = UUID()
        attachments.append(ComposeAttachment(
            id: id,
            url: url,
            mime: "",
            dim: .zero,
            durationSec: nil,
            sha256Hex: nil,
            localBytes: nil
        ))
        content = AttachmentModel.removeBareUrlOccurrence(content, url: url)
        dismissedOfferUrls.remove(url)
        recomputeHashtags()
        Task { await fetchRemoteMediaMeta(url: url, slotId: id) }
    }

    /// Best-effort metadata for a pasted-link slot: HEAD for the
    /// Content-Type (a video URL must not be downloaded to be identified),
    /// then a GET for images. The fetched bytes double as the slot's
    /// thumbnail — the app has them in hand, so the strip never depends on
    /// a second network hit that a rate-limited host can refuse. A failure
    /// leaves the slot with unknown metadata — the URL still publishes;
    /// only imeta richness and the instant thumb are lost.
    private func fetchRemoteMediaMeta(url: String, slotId: UUID) async {
        guard let parsed = URL(string: url),
              let scheme = parsed.scheme?.lowercased(),
              scheme == "https" || scheme == "http" else { return }
        var mime = ""
        if let head = await remoteContentType(parsed) {
            if head.hasPrefix("video/") {
                applyRemoteMeta(mime: head, dim: .zero, data: nil, slotId: slotId)
                return
            }
            if head.hasPrefix("image/") { mime = head }
        }
        var req = URLRequest(url: parsed)
        req.timeoutInterval = 15
        guard let (data, response) = try? await URLSession.shared.data(for: req),
              let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode) else {
            if !mime.isEmpty { applyRemoteMeta(mime: mime, dim: .zero, data: nil, slotId: slotId) }
            return
        }
        if mime.isEmpty {
            let serverMime = (http.value(forHTTPHeaderField: "Content-Type") ?? "")
                .split(separator: ";").first.map { String($0).trimmingCharacters(in: .whitespaces) } ?? ""
            if serverMime.hasPrefix("image/") || serverMime.hasPrefix("video/") {
                mime = serverMime
            } else if let sniffed = sniffImageMime(data) {
                mime = sniffed
            } else {
                mime = Self.mimeFromPathExtension(parsed.pathExtension)
            }
        }
        var dim = CGSize.zero
        var thumbBytes: Data?
        if mime.hasPrefix("image/"), data.count <= 20 * 1024 * 1024 {
            if let image = UIImage(data: data) {
                dim = image.size
                thumbBytes = data
            }
        }
        applyRemoteMeta(mime: mime, dim: dim, data: thumbBytes, slotId: slotId)
    }

    private func remoteContentType(_ url: URL) async -> String? {
        var req = URLRequest(url: url)
        req.httpMethod = "HEAD"
        req.timeoutInterval = 10
        guard let (_, response) = try? await URLSession.shared.data(for: req),
              let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode) else { return nil }
        let type = (http.value(forHTTPHeaderField: "Content-Type") ?? "")
            .split(separator: ";").first.map { String($0).trimmingCharacters(in: .whitespaces) } ?? ""
        return type.isEmpty ? nil : type
    }

    /// Internal (not private) so `AttachmentModelTests` can pin the merge
    /// semantics without a network round-trip: empty mime / zero dim / nil
    /// data keep what the slot already had, so a partial fetch can't erase
    /// known fields.
    func applyRemoteMeta(mime: String, dim: CGSize, data: Data?, slotId: UUID) {
        guard let index = attachments.firstIndex(where: { $0.id == slotId }) else { return }
        let slot = attachments[index]
        // The slot may have been reordered, described, or duplicated in the
        // meantime — rewrite in place by id and nothing else moves.
        attachments[index] = ComposeAttachment(
            id: slot.id,
            url: slot.url,
            mime: mime.isEmpty ? slot.mime : mime,
            dim: dim == .zero ? slot.dim : dim,
            durationSec: slot.durationSec,
            sha256Hex: slot.sha256Hex,
            localBytes: data ?? slot.localBytes,
            altText: slot.altText,
        )
    }

    /// Extension-based mime fallback for servers that send no useful
    /// Content-Type. Matches the upload pipeline's common formats.
    nonisolated static func mimeFromPathExtension(_ ext: String) -> String {
        switch ext.lowercased() {
        case "jpg", "jpeg": return "image/jpeg"
        case "png": return "image/png"
        case "gif": return "image/gif"
        case "webp": return "image/webp"
        case "heic", "heif": return "image/heic"
        case "avif": return "image/avif"
        case "mp4", "m4v": return "video/mp4"
        case "mov": return "video/quicktime"
        case "webm": return "video/webm"
        default: return ""
        }
    }

    /// Handle images from a SwiftUI `.onPasteCommand([UTType.image])` callback.
    /// Each provider is loaded to bytes, compressed, and uploaded to Blossom — same
    /// pipeline as the photo picker; the result lands in an attachment slot and
    /// the live preview renders it alongside the thumbnail.
    func addPastedImages(_ providers: [NSItemProvider]) async {
        guard !providers.isEmpty else { return }
        uploadProgress = providers.count > 1 ? "Loading \(providers.count) images…" : "Loading…"
        defer { if uploadProgress != nil { uploadProgress = nil } }

        var loaded: [(data: Data, mime: String)] = []
        for provider in providers {
            if let result = await loadPastedImageData(from: provider) {
                loaded.append(result)
            }
        }
        guard !loaded.isEmpty else { return }

        let total = loaded.count
        for (i, item) in loaded.enumerated() {
            await uploadImageBytes(data: item.data, mime: item.mime, progressIndex: i, total: total)
        }
        uploadProgress = nil
    }

    /// Preference order matters: Safari's "Copy Image" on an animated GIF
    /// publishes BOTH `com.compuserve.gif` and `public.png` representations,
    /// and we have to read the GIF first or the PNG (frame zero) wins and
    /// the animation is gone before bytes ever reach the compressor.
    /// Animated formats first, then static.
    private static let pasteImageTypes: [(typeId: String, mime: String)] = [
        ("com.compuserve.gif", "image/gif"),
        ("org.webmproject.webp", "image/webp"),
        ("public.png", "image/png"),
        ("public.jpeg", "image/jpeg"),
        ("public.heic", "image/heic")
    ]

    private func loadPastedImageData(from provider: NSItemProvider) async -> (data: Data, mime: String)? {
        // Source URL preserves animation when the inline bytes do not.
        // Most browsers rasterize images on "Copy Image" — Chromium for
        // example only writes `public.png` (frame zero of the source GIF)
        // even when the source was animated. Fetching the original URL
        // sidesteps that and gets the bytes the server actually serves.
        let sourceUrl = await pasteboardSourceImageUrl(from: provider)
        var inline: (data: Data, mime: String)?
        for entry in Self.pasteImageTypes where provider.hasItemConformingToTypeIdentifier(entry.typeId) {
            if let data = await loadDataRepresentation(from: provider, typeIdentifier: entry.typeId) {
                inline = (data, entry.mime)
                break
            }
        }
        // Inline bytes already animated → no need to hit the network.
        if let inline, MediaCompressor.isAnimated(inline.data) {
            return inline
        }
        // Try the source URL when the inline bytes are static (or absent)
        // and the URL looks like it might be image-flavoured. We trust the
        // fetched bytes when they're animated; otherwise stick with whatever
        // the clipboard provided so we don't pay a network round-trip for a
        // worse result.
        if let sourceUrl, let fetched = await fetchUrlImageBytes(sourceUrl) {
            if MediaCompressor.isAnimated(fetched.data) {
                return fetched
            }
            if inline == nil {
                return fetched
            }
        }
        if let inline { return inline }
        // Fallback for type-id-less providers (rare): re-encode anything decodable as JPEG.
        if let data = await loadDataRepresentation(from: provider, typeIdentifier: "public.image"),
           let img = UIImage(data: data),
           let jpeg = img.jpegData(compressionQuality: 0.92) {
            return (jpeg, "image/jpeg")
        }
        return nil
    }

    /// UTIs that browsers / share extensions use to carry the source URL of
    /// a copied image. Checked in order; first hit wins.
    private static let pasteSourceUrlTypeIds: [String] = [
        "org.chromium.source-url",
        "public.url",
        "public.utf8-plain-text"
    ]

    private func pasteboardSourceImageUrl(from provider: NSItemProvider) async -> URL? {
        for typeId in Self.pasteSourceUrlTypeIds where provider.hasItemConformingToTypeIdentifier(typeId) {
            guard let data = await loadDataRepresentation(from: provider, typeIdentifier: typeId) else { continue }
            guard let string = String(data: data, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
                  !string.isEmpty else { continue }
            guard let url = URL(string: string), let scheme = url.scheme?.lowercased(),
                  scheme == "https" || scheme == "http" else { continue }
            return url
        }
        return nil
    }

    private func fetchUrlImageBytes(_ url: URL) async -> (data: Data, mime: String)? {
        var req = URLRequest(url: url)
        req.setValue("image/*", forHTTPHeaderField: "Accept")
        req.timeoutInterval = 10
        do {
            let (data, response) = try await URLSession.shared.data(for: req)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else { return nil }
            // Trust the server's Content-Type only when it's an image MIME;
            // otherwise sniff the bytes so a `text/html` redirect page doesn't
            // get uploaded as an image.
            let serverMime = (http.value(forHTTPHeaderField: "Content-Type") ?? "")
                .split(separator: ";").first.map { String($0).trimmingCharacters(in: .whitespaces) } ?? ""
            let mime: String
            if serverMime.hasPrefix("image/") {
                mime = serverMime
            } else if let sniffed = sniffImageMime(data) {
                mime = sniffed
            } else {
                return nil
            }
            return (data, mime)
        } catch {
            return nil
        }
    }

    /// Magic-byte sniff for the formats our compressor handles. Used when the
    /// server doesn't send a useful `Content-Type` header (e.g. CDNs that
    /// return `application/octet-stream`).
    private func sniffImageMime(_ data: Data) -> String? {
        guard data.count >= 12 else { return nil }
        let p = data.prefix(12)
        if p.starts(with: [0x47, 0x49, 0x46]) { return "image/gif" }
        if p.starts(with: [0x89, 0x50, 0x4E, 0x47]) { return "image/png" }
        if p.starts(with: [0xFF, 0xD8, 0xFF]) { return "image/jpeg" }
        if p.starts(with: [0x52, 0x49, 0x46, 0x46]) && p.dropFirst(8).starts(with: [0x57, 0x45, 0x42, 0x50]) {
            return "image/webp"
        }
        return nil
    }

    private func loadDataRepresentation(from provider: NSItemProvider, typeIdentifier: String) async -> Data? {
        await withCheckedContinuation { cont in
            provider.loadDataRepresentation(forTypeIdentifier: typeIdentifier) { data, _ in
                cont.resume(returning: data)
            }
        }
    }

    private func uploadImageBytes(data: Data, mime: String, progressIndex: Int, total: Int) async {
        let pendingId = UUID()
        guard let compressed = try? MediaCompressor.compressImage(data: data, mime: mime) else {
            lastError = PhotoLocationCleaner.Uncleanable.message
            return
        }
        let pending = ComposeAttachment(
            id: pendingId,
            url: nil,
            mime: compressed.mime,
            dim: compressed.dim,
            durationSec: nil,
            sha256Hex: nil,
            localBytes: data
        )
        attachments.append(pending)
        uploadProgress = total > 1 ? "Uploading \(progressIndex + 1)/\(total)…" : "Uploading…"
        do {
            let result = try await BlossomClient.upload(
                bytes: compressed.data,
                mime: compressed.mime,
                servers: blossomServers,
                keypair: signingKeypair
            )
            if let idx = attachments.firstIndex(where: { $0.id == pendingId }) {
                // Same alt-preservation as the picker path — the chip is
                // tappable during the upload and the replace must not wipe it.
                let savedAlt = attachments[idx].altText
                attachments[idx] = ComposeAttachment(
                    id: pendingId,
                    url: result.url,
                    mime: compressed.mime,
                    dim: compressed.dim,
                    durationSec: nil,
                    sha256Hex: result.sha256Hex,
                    localBytes: nil,
                    altText: savedAlt,
                )
            }
        } catch {
            attachments.removeAll { $0.id == pendingId }
            lastError = "Upload failed: \(error)"
        }
    }

    /// Attach a GIF picked from gifs.nostr.build. Every result is already
    /// hosted on a Nostr media host, so the URL is attached as-is — nothing
    /// is uploaded, exactly like picker-uploaded media the URL never touches
    /// the editor text. The GIF's own title seeds the alt description, so a
    /// picked GIF publishes with a NIP-92 `imeta` `alt` slot unless the
    /// writer clears it.
    func attachPickedGif(_ gif: Gif) {
        attachments.append(ComposeAttachment(
            id: UUID(),
            url: gif.url,
            mime: gif.mime,
            dim: CGSize(width: gif.width, height: gif.height),
            durationSec: nil,
            sha256Hex: nil,
            localBytes: nil,
            altText: gif.title.isEmpty ? nil : gif.title
        ))
    }

    // MARK: - Publish

    /// Begin the 10-second undo countdown. Caller must keep the view alive — the
    /// publish fires after the timer elapses unless `cancelPublish()` is called.
    /// When `scheduleAt` is set, the countdown is skipped (no rush — the
    /// scheduler holds the post until the chosen time).
    func publish() {
        guard countdownSeconds == nil, !isPublishing else { return }
        if let validation = validate() {
            lastError = validation
            return
        }
        lastError = nil
        if scheduleEnabled {
            // Flip `isPublishing` synchronously so the button shows the
            // spinner the moment the user taps. The pipeline's own
            // `isPublishing = true` becomes a no-op; the `defer` still
            // resets it on completion.
            isPublishing = true
            Task { await runPublishPipeline() }
            return
        }
        // Resolve the user's undo-timer preference. Replies opt out by
        // default — the default user wants confirmation on top-level posts
        // but expects replies to send immediately like a chat.
        let settings = AppSettings.shared
        let isReply: Bool = { if case .reply = mode { return true } else { return false } }()
        let useTimer = settings.postUndoTimerEnabled && (!isReply || settings.postUndoTimerForReplies)
        guard useTimer, settings.postUndoTimerSeconds > 0 else {
            isPublishing = true
            Task { await runPublishPipeline() }
            return
        }
        let totalSeconds = settings.postUndoTimerSeconds
        // Show the countdown UI synchronously — without this the button
        // stays on "Publish" until the Task scheduled below first runs,
        // which on a busy main actor reads as a 1–2 s no-op.
        countdownSeconds = totalSeconds
        countdownTotalSeconds = totalSeconds
        countdownStartedAt = Date()
        countdownTask = Task { @MainActor [weak self] in
            guard let self else { return }
            for n in stride(from: totalSeconds - 1, through: 1, by: -1) {
                do {
                    try await Task.sleep(for: .seconds(1))
                } catch {
                    return
                }
                self.countdownSeconds = n
            }
            do {
                try await Task.sleep(for: .seconds(1))
            } catch {
                return
            }
            self.countdownSeconds = nil
            self.countdownStartedAt = nil
            await self.runPublishPipeline()
        }
    }

    func publishNow() {
        countdownTask?.cancel()
        countdownTask = nil
        countdownSeconds = nil
        countdownStartedAt = nil
        Task { await runPublishPipeline() }
    }

    func cancelPublish() {
        countdownTask?.cancel()
        countdownTask = nil
        countdownSeconds = nil
        countdownStartedAt = nil
        mineTask?.cancel()
        mineTask = nil
        if commentSender.isMining {
            // The publish that is waiting for it clears the rest when it ends.
            commentSender.stopMining()
            return
        }
        isPublishing = false
        isMining = false
        miningAttempts = 0
    }

    // MARK: - Drafts

    static let draftNotEditableMessage =
        "This kind of draft can't be edited here yet. Open it in the app you wrote it in."

    /// Whether the composer can save `draft` back as what it is. Saving reuses
    /// the draft's `d` tag, so opening anything else would replace it: an
    /// article became a plain note without its title, image and tags.
    static func canReopen(_ draft: Nip37.Draft, recipeComments: Bool = FeatureFlags.recipeCommentsEnabled) -> Bool {
        // A private reply whose parent isn't named would open as a public post.
        if draft.tags.contains(where: { $0.first == Nip37.privateReplyTag }), draft.tagValue("e") == nil { return false }
        switch draft.innerKind {
        case 1, Nip88.kindPoll:
            return true
        case Nip69.kindZapPoll:
            // The composer has no field for it, so a save would drop it.
            return draft.tagValue("consensus_threshold") == nil
        case Nip22.kindComment:
            if recipeComments, recipeStandIn(draftTags: draft.tags) != nil { return true }
            // Otherwise only an answer to another comment can be rebuilt from
            // its tags. A comment on a post, an article or a web page would
            // come back as an answer to a comment.
            guard ["E", "A", "I"].contains(where: { draft.tagValue($0) != nil }),
                  draft.tagValue("e") != nil else { return false }
            return (draft.tagValue("k") ?? String(Nip22.kindComment)) == String(Nip22.kindComment)
        case Nip68.kindPicture, Nip71.kindVideoHorizontal, Nip71.kindVideoVertical:
            // Gallery posts written here have no title; one from another app
            // would lose it. The media decides the kind on save.
            return draft.tagValue("title") == nil
                && galleryKind(for: parseImetaAttachments(tags: draft.tags)) == draft.innerKind
        default:
            return false
        }
    }

    /// Hydrate the composer from a previously saved draft. Reply context is
    /// reconstructed from the draft's `e` and `p` tags — when the parent event
    /// isn't in cache we synthesize a stub `NostrEvent` with id+pubkey only,
    /// matching the Android client's behavior.
    ///
    /// Does nothing for a draft the composer can't save back (`canReopen`);
    /// the Drafts list says so before it gets here.
    func loadDraft(_ draft: Nip37.Draft) {
        guard Self.canReopen(draft, recipeComments: recipeComments) else { return }
        currentDraftId = draft.dTag
        openedDraftSavedAt = draft.createdAt
        openedDraftKind = draft.innerKind
        draftBase = draft.base ?? draft.createdAt
        olderCopies = draft.olderCopies
        // The composer started from the autosave, which is another post.
        unlinkAutosave()
        mentions = []
        scheduleAt = nil
        scheduleNotice = nil
        explicit = draft.tags.contains { $0.first == "content-warning" }
        explicitReason = draft.tagValue("content-warning") ?? ""
        explicitChangedAt = draft.tags.first { $0.first == DraftFormat.sensitiveTag && $0.count >= 3 }.flatMap { Int($0[2]) } ?? 0
        restorePoll(from: draft)
        // Restore the composer mode from the draft's inner kind. Kind 20
        // (NIP-68 picture) and 21 / 22 (NIP-71 short-form video) round-trip
        // as gallery posts; kind 1 stays in text mode. Without this, a
        // gallery draft would silently reopen in text mode and republish
        // as a kind-1 note with the URLs spliced into the body.
        let isGalleryKind = (draft.innerKind == Nip68.kindPicture
                             || draft.innerKind == Nip71.kindVideoHorizontal
                             || draft.innerKind == Nip71.kindVideoVertical)
        if isGalleryKind && mode.allowsGalleryToggle {
            galleryMode = true
        }
        // The links follow the words, each described by its `imeta` if there is
        // one. Galleries, and drafts older versions of these apps saved, have
        // them in `imeta` only.
        let described = Self.parseImetaAttachments(tags: draft.tags)
        if isGalleryKind {
            content = draft.content
            attachments = described
        } else {
            let (text, urls) = DraftFormat.split(draft.content, described: Set(described.compactMap(\.url)))
            content = text
            attachments = urls.map { url in described.first { $0.url == url } ?? Self.attachment(url: url) }
                + described.filter { !draft.content.contains($0.url ?? "") }
        }
        restoreQuotes(from: draft)
        recomputeHashtags()

        // Mentions persist in the body as `nostr:nprofile1...` URIs. Convert
        // each back to `@displayName` and seed `mentions` so the rich editor
        // can render them as pills — without this, drafts come back as raw
        // bech32 strings even though the on-disk format is identical to what
        // `materializeMentions` produces for a fresh post. `materializeMentions`
        // at publish time will turn them back into URIs, so this is a pure
        // display rehydrate.
        rehydrateMentionsFromContent()

        // Reconstruct reply / quote context from draft tags, preserving validated
        // public `wss://` relay hints and referenced author pubkeys across save/resume.
        restoredParentRelayHint = nil
        restoredRootRelayHint = nil
        restoredQuoteRelayHint = nil

        let hasNip22RootScope = draft.tags.contains { tag in
            tag.count >= 2 && (tag[0] == "E" || tag[0] == "A" || tag[0] == "I") && !tag[1].isEmpty
        }
        if recipeComments, draft.innerKind == Nip22.kindComment,
           let recipe = Self.recipeStandIn(draftTags: draft.tags) {
            // A comment on the recipe itself: its parent is the recipe, not a comment.
            restoredParentRelayHint = Nip22.rootRelayHint(of: NostrEvent(
                id: "", pubkey: "", kind: draft.innerKind, createdAt: 0, tags: draft.tags, content: "", sig: ""
            ))
            mode = .reply(parent: recipe, root: nil)
        } else if draft.innerKind == Nip22.kindComment,
           hasNip22RootScope,
           let eTag = draft.tags.first(where: { $0.count >= 2 && $0[0] == "e" }) {
            let parentId = eTag[1]
            let parentAuthor = (eTag.count >= 4 && !eTag[3].isEmpty)
                ? eTag[3]
                : (draft.tags.first(where: { $0.count >= 2 && $0[0] == "p" })?[1] ?? "")
            restoredParentRelayHint = eTag.count >= 3 ? RelayUrlValidator.sanitizePublicHint(eTag[2]) : nil

            let rootScopeNames: Set<String> = ["E", "A", "I", "K", "P"]
            let sanitizedScope: [[String]] = draft.tags.compactMap { tag in
                guard let name = tag.first, rootScopeNames.contains(name),
                      tag.count >= 2, !tag[1].isEmpty else { return nil }
                switch name {
                case "E":
                    let hint = tag.count >= 3 ? RelayUrlValidator.publicHintOrEmpty(tag[2]) : ""
                    if tag.count >= 4 && !tag[3].isEmpty {
                        return ["E", tag[1], hint, tag[3]]
                    }
                    return hint.isEmpty ? ["E", tag[1]] : ["E", tag[1], hint]
                case "A":
                    let hint = tag.count >= 3 ? RelayUrlValidator.publicHintOrEmpty(tag[2]) : ""
                    return hint.isEmpty ? ["A", tag[1]] : ["A", tag[1], hint]
                case "P":
                    let hint = tag.count >= 3 ? RelayUrlValidator.publicHintOrEmpty(tag[2]) : ""
                    return hint.isEmpty ? ["P", tag[1]] : ["P", tag[1], hint]
                default:
                    return tag
                }
            }
            let parentStub = NostrEvent(
                id: parentId, pubkey: parentAuthor, kind: Nip22.kindComment,
                createdAt: 0, tags: sanitizedScope, content: "", sig: ""
            )
            restoredRootRelayHint = Nip22.rootRelayHint(of: parentStub)
            mode = .reply(parent: parentStub, root: nil)
        } else {
            let replyTag = draft.tags.first(where: {
                $0.count >= 4 && $0[0] == "e" && $0[3] == "reply"
            })
            let rootTag = draft.tags.first(where: {
                $0.count >= 4 && $0[0] == "e" && $0[3] == "root"
            })
            let parentTag = replyTag ?? rootTag ?? draft.tags.first(where: {
                $0.count >= 2 && $0[0] == "e" && !($0.count >= 4 && $0[3] == "mention")
            })
            if let parentTag, parentTag.count >= 2 {
                let parentId = parentTag[1]
                restoredParentRelayHint = parentTag.count >= 3
                    ? RelayUrlValidator.sanitizePublicHint(parentTag[2])
                    : nil

                let rootAuthorFromTag: String = {
                    guard let rootTag, rootTag.count >= 5, !rootTag[4].isEmpty else { return "" }
                    return rootTag[4]
                }()
                let parentAuthor: String = {
                    if parentTag.count >= 5, !parentTag[4].isEmpty {
                        return parentTag[4]
                    }
                    let pValues = draft.tags.compactMap { tag -> String? in
                        guard tag.count >= 2, tag[0] == "p", !tag[1].isEmpty else { return nil }
                        return tag[1]
                    }
                    if replyTag != nil {
                        return pValues.last ?? ""
                    }
                    return pValues.first ?? ""
                }()

                var parentStubTags: [[String]] = []
                let rootStub: NostrEvent? = {
                    guard let rootTag, rootTag.count >= 2, rootTag[1] != parentId else { return nil }
                    let rootId = rootTag[1]
                    let cleanRootHint = rootTag.count >= 3
                        ? RelayUrlValidator.publicHintOrEmpty(rootTag[2])
                        : ""
                    restoredRootRelayHint = cleanRootHint.isEmpty ? nil : cleanRootHint

                    var reconstructedRoot = ["e", rootId, cleanRootHint, "root"]
                    if !rootAuthorFromTag.isEmpty {
                        reconstructedRoot.append(rootAuthorFromTag)
                    }
                    parentStubTags.append(reconstructedRoot)

                    return NostrEvent(
                        id: rootId, pubkey: rootAuthorFromTag, kind: 1,
                        createdAt: 0, tags: [], content: "", sig: ""
                    )
                }()

                var seenP = Set<String>()
                for tag in draft.tags where tag.count >= 2 && tag[0] == "p" && !tag[1].isEmpty {
                    if seenP.insert(tag[1]).inserted {
                        parentStubTags.append(["p", tag[1]])
                    }
                }

                let parentStub = NostrEvent(
                    id: parentId, pubkey: parentAuthor, kind: 1,
                    createdAt: 0, tags: parentStubTags, content: "", sig: ""
                )
                mode = .reply(parent: parentStub, root: rootStub)
            } else if let quoteTag = Self.quoteShownAsCard(in: draft) {
                let quotedId = quoteTag[1]
                restoredQuoteRelayHint = quoteTag.count >= 3
                    ? RelayUrlValidator.sanitizePublicHint(quoteTag[2])
                    : nil
                let quotedAuthor: String = {
                    if quoteTag.count >= 4, !quoteTag[3].isEmpty { return quoteTag[3] }
                    return draft.tags.first(where: { $0.count >= 2 && $0[0] == "p" })?[1] ?? ""
                }()
                // An `a` tag means the quoted event is addressable (recipe, article):
                // keep its kind and d-tag so the reopened draft still embeds `naddr`.
                let address = draft.tags.first(where: { $0.count >= 2 && $0[0] == "a" })
                    .flatMap { Nip18.parseCoordinate($0[1]) }
                let stub = NostrEvent(
                    id: quotedId, pubkey: address?.pubkey ?? quotedAuthor, kind: address?.kind ?? 1,
                    createdAt: 0, tags: address.map { [["d", $0.dTag]] } ?? [], content: "", sig: ""
                )
                mode = .quote(stub)
            }
        }

        // Android saves a private reply as a draft too, marked inside its encrypted part.
        // It has to open as private here, or it would be sent for everyone to see.
        if case .reply = mode, draft.tags.contains(where: { $0.first == Nip37.privateReplyTag }) {
            isPrivate = true
        }
        carriedTags = DraftFormat.carried(
            draft.tags,
            rebuilt: buildBaseTags(kind: determineKind(), materializedContent: materializeMentions(content)),
            isPoll: pollEnabled, hashtags: hashtags
        )
        openedDraftKey = draft.isWaiting ? nil : draftForSave(draft.dTag, relayHints: nil).map(Nip37.copyKey)
    }

    /// The quote the composer shows as a card and adds to the end of the post
    /// by itself. One written inside a sentence, a second one, or one in a
    /// reply stays a link in the text.
    private static func quoteShownAsCard(in draft: Nip37.Draft) -> [String]? {
        guard let tag = draft.tags.first(where: { $0.count >= 2 && $0[0] == "q" }),
              Hex.decode(tag[1])?.count == 32 else { return nil }
        let names = quoteNames(tag, in: draft)
        let isInText = !DraftFormat.quotes(in: draft.content).isDisjoint(with: names)
        let isAParagraph = draft.content.components(separatedBy: "\n\n").contains { DraftFormat.quotedNote($0).map(names.contains) ?? false }
        return !isInText || isAParagraph ? tag : nil
    }

    /// An article is quoted by its id here and linked by its address.
    private static func quoteNames(_ tag: [String], in draft: Nip37.Draft) -> Set<String> {
        let address = draft.tags.first { $0.count >= 2 && $0[0] == "a" && Nip18.parseCoordinate($0[1]) != nil }?[1]
        return Set([tag[1], address].compactMap { $0 })
    }

    /// The card's link leaves the text, and a quote named only in a tag gets one.
    private func restoreQuotes(from draft: Nip37.Draft) {
        guard !galleryMode else { return }
        let isReply = draft.tags.contains { $0.count >= 2 && $0[0] == "e" && !($0.count >= 4 && $0[3] == "mention") }
        let card = isReply || draft.innerKind == Nip22.kindComment ? nil : Self.quoteShownAsCard(in: draft)
        if let card {
            let names = Self.quoteNames(card, in: draft)
            var paragraphs = content.components(separatedBy: "\n\n")
            if let at = paragraphs.lastIndex(where: { DraftFormat.quotedNote($0).map(names.contains) ?? false }) {
                paragraphs.remove(at: at)
                content = paragraphs.joined(separator: "\n\n")
            }
        }
        for tag in draft.tags where tag.count >= 2 && tag[0] == "q" && tag != card {
            guard DraftFormat.quotes(in: draft.content).isDisjoint(with: Self.quoteNames(tag, in: draft)), let link = DraftFormat.link(forQuote: tag) else { continue }
            content = DraftFormat.paragraphs(content, link)
        }
    }

    private static func attachment(url: String) -> ComposeAttachment {
        let isVideo = ["mp4", "mov", "webm", "m3u8", "m4v"].contains(URL(string: url)?.pathExtension.lowercased() ?? "")
        return ComposeAttachment(
            id: UUID(), url: url, mime: isVideo ? "video/mp4" : "image/jpeg", dim: .zero,
            durationSec: nil, sha256Hex: nil, localBytes: nil
        )
    }

    /// What goes in the draft: the note as posting would write it, with the tags
    /// only drafts have. Nil when there is nothing to save.
    func draftNote(relayHints: ResolvedTagHints?) -> (kind: Int, content: String, tags: [[String]])? {
        let uploaded = attachments.filter { $0.url != nil }
        guard !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !uploaded.isEmpty || hasPollOptions else { return nil }
        let kind = determineKind()
        let words = materializeMentions(content)
        var body = words.trimmingCharacters(in: .whitespacesAndNewlines)
        if !galleryMode {
            body = AttachmentModel.composeNoteContent(text: body, media: uploaded)
            if case .quote(let event) = mode, !isQuoted(event, in: body) {
                let hints = quoteRelayHintsForUri(primaryHint: (relayHints ?? cachedTagRelayHints()).quoteHint)
                body = DraftFormat.paragraphs(body, Nip18.appendQuoteUri(content: "", quoting: event, relayHints: hints))
            }
        }
        // `imeta` for every attachment, described or not, so that all its details come back.
        var tags = buildBaseTags(kind: kind, materializedContent: words, relayHints: relayHints, forDraft: true)
            .filter { !["client", "imeta"].contains($0.first) }
        tags.append(contentsOf: AttachmentModel.draftImetaTags(for: uploaded))
        if explicitChangedAt > 0 {
            tags.append([DraftFormat.sensitiveTag, explicit ? "on" : "off", String(explicitChangedAt)])
        }
        return (kind, body, DraftFormat.adding(carriedTags, to: tags, content: body))
    }

    private func isQuoted(_ event: NostrEvent, in body: String) -> Bool {
        let quoted = DraftFormat.quotes(in: body)
        return quoted.contains(event.id) || Nip18.coordinate(of: event).map(quoted.contains) == true
    }

    /// Put a saved poll's settings back. Without them the composer opened on the
    /// question alone, and saving again turned the poll into a note.
    private func restorePoll(from draft: Nip37.Draft, now: Int = NostrClock.now()) {
        let isZap = draft.innerKind == Nip69.kindZapPoll
        pollEnabled = isZap || draft.innerKind == Nip88.kindPoll
        guard pollEnabled else { return }
        let poll = NostrEvent(
            id: "", pubkey: "", kind: draft.innerKind, createdAt: draft.createdAt, tags: draft.tags, content: "", sig: ""
        )
        isZapPoll = isZap
        let options = isZap
            ? Nip69.parseZapPollOptions(poll).sorted { $0.index < $1.index }.map(\.label)
            : Nip88.parsePollOptions(poll).map(\.label)
        // The editor always shows at least two fields; blank ones aren't saved.
        pollOptions = options + Array(repeating: "", count: max(0, 2 - options.count))
        pollType = isZap ? .singlechoice : Nip88.parsePollType(poll)
        zapPollMinSats = isZap ? Nip69.parseValueMinimum(poll) : nil
        zapPollMaxSats = isZap ? Nip69.parseValueMaximum(poll) : nil
        pollOtherLength = nil
        pollIsOpenEnded = false
        switch DraftFormat.PollEnds(tags: draft.tags) {
        case .after(let seconds):
            pollDurationPreset = PollDurationPreset.allCases.first { Int($0.seconds) == seconds }
            pollDurationIsCustom = false
            pollOtherLength = pollDurationPreset == nil ? seconds : nil
            pollEndsAt = now + seconds
        case .at(let time) where time > now:
            pollDurationPreset = nil
            pollDurationIsCustom = true
            pollEndsAt = time
            pollCustomEndDate = Date(timeIntervalSince1970: TimeInterval(time))
        case .at:
            // It would be over before it was posted: back to the default length.
            pollDurationPreset = .oneDay
            pollDurationIsCustom = false
            pollEndsAt = now + Int(PollDurationPreset.oneDay.seconds)
        case .never:
            pollDurationPreset = nil
            pollDurationIsCustom = false
            pollEndsAt = nil
        }
    }

    private var pollEndsForDraft: DraftFormat.PollEnds {
        if let pollLength { return .after(seconds: pollLength) }
        return pollDurationIsCustom ? pollEndsAt.map { .at($0) } ?? .never : .never
    }

    /// The recipe a saved comment answers, rebuilt from the comment's own tags. Unsigned:
    /// it only says where the comment goes. Nil when the comment answers a comment.
    private static func recipeStandIn(draftTags tags: [[String]]) -> NostrEvent? {
        func value(_ name: String) -> String? { tags.first { $0.count >= 2 && $0[0] == name }?[1] }
        guard value("k") == String(RecipeParser.recipeKind),
              let address = value("a").flatMap(Nip18.parseCoordinate),
              address.kind == RecipeParser.recipeKind else { return nil }
        return NostrEvent(
            id: value("e") ?? "", pubkey: address.pubkey, kind: address.kind,
            createdAt: 0, tags: [["d", address.dTag]], content: "", sig: ""
        )
    }

    /// The composer as a draft under `dTag`, or nil when there is nothing to
    /// save. Without `relayHints`, only the ones already known are used.
    private func draftForSave(_ dTag: String, relayHints: ResolvedTagHints?) -> Nip37.Draft? {
        guard let note = draftNote(relayHints: relayHints) else { return nil }
        let isNew = currentDraftId == nil && dTag != autosaveDraftId
        let savedAt = isNew ? 0 : currentDraftId != nil ? openedDraftSavedAt : autosaveSavedAt
        return Nip37.Draft(
            dTag: dTag, innerKind: note.kind, content: note.content, tags: note.tags,
            // Of two versions saved in the same second, relays may keep the older.
            createdAt: max(NostrClock.now(), savedAt + 1), wrapperEventId: "",
            base: isNew ? 0 : WaitingDrafts.base(dTag, savedAt: savedAt, base: draftBase, signingKeypair.pubkey)
        )
    }

    /// Save the current buffer as a NIP-37 draft: on this phone first, then on
    /// the relays. Calling repeatedly updates the same `d` tag.
    ///
    /// Returns the draft, or nil when there was nothing to save. While no relay
    /// has it, it `isWaiting` and is sent again later. Callers use it to wire a
    /// "Draft saved → tap to reopen" toast.
    @discardableResult
    func saveDraft() async -> Nip37.Draft? {
        // Drafts go to relays, if encrypted, and stay on this phone as text
        // until they do. A private reply opted out of both.
        if isPrivate { return nil }
        // The text is safe before the first wait below.
        flushLocalAutosave()
        let hints = await resolveTagRelayHints()
        let openedDraft = currentDraftId != nil
        let dTag = draftIdForSave()
        guard !isPrivate, let draft = draftForSave(dTag, relayHints: hints) else { return nil }

        if openedDraft {
            Self.forgetOutdatedAutosaves(newest: [dTag: draft.createdAt], pubkey: keypair.pubkey)
        } else {
            linkAutosave(toDraft: dTag, savedAt: draft.createdAt)
        }
        currentDraftId = dTag
        openedDraftSavedAt = draft.createdAt
        openedDraftKind = draft.innerKind
        openedDraftKey = Nip37.copyKey(draft)
        draftBase = draft.base ?? 0
        // They were copies of what this save replaces.
        let copies = olderCopies
        olderCopies = []

        // It is safe on this phone, so the composer closes without waiting for
        // the relays.
        draftSaved = true
        let saved = await draftRelays.save(draft, keypair: signingKeypair)
        if currentDraftId == dTag {
            currentDraftId = saved.dTag
            openedDraftSavedAt = saved.createdAt
            draftBase = saved.base ?? 0
        }
        if autosaveDraftId == dTag {
            autosaveDraftId = saved.dTag
            autosaveSavedAt = saved.createdAt
        }
        await draftRelays.delete(copies, keypair: signingKeypair)
        return saved
    }

    /// Delete the draft this post came from. Called once the post is out.
    private func clearDraftOnPublish() async {
        await draftRelays.delete(takeDraftsToClear(), keypair: signingKeypair)
    }

    /// The opened or restored draft and its older copies, and no longer this
    /// composer's.
    func takeDraftsToClear() -> [Nip37.Draft.Ref] {
        let own = currentDraftId ?? (signingKeypair.pubkey == keypair.pubkey ? autosaveDraftId : nil)
        defer {
            currentDraftId = nil
            openedDraftKind = nil
            olderCopies = []
            unlinkAutosave()
        }
        guard let own else { return [] }
        // Its time too: a delete older than the draft would do nothing.
        let savedAt = currentDraftId != nil ? openedDraftSavedAt : autosaveSavedAt
        return [.init(dTag: own, kind: openedDraftKind ?? determineKind(), createdAt: savedAt)] + olderCopies
    }

    // MARK: - Scheduling

    func setSchedule(_ date: Date?) {
        // The schedule control is disabled for a private reply; this is the
        // same rule for any other caller.
        if date != nil, isPrivate { return }
        scheduleAt = date
        scheduleNotice = nil
    }

    /// When the poll closes, as it will be published. Posted now, that is the
    /// time the editor stamped. Scheduled, a preset counts from the *publish*
    /// time (a one-day poll scheduled for Friday closes on Saturday, and is
    /// not refused by the server for closing before it opens); a custom end
    /// date stays the date that was picked.
    var pollEndsAtForPublish: Int? {
        guard let scheduleAt else { return pollEndsAt }
        if pollDurationIsCustom { return pollEndsAt }
        return pollLength.map { Int(scheduleAt.timeIntervalSince1970) + $0 }
    }

    /// A scheduled poll must stay open more than 60 s after it publishes
    /// (the contract's `poll_closes_before_publish`). Only a custom end date
    /// can break that; it is blocked here rather than at the server.
    var pollClosesBeforeScheduledPublish: Bool {
        guard pollEnabled, let scheduleAt, let endsAt = pollEndsAtForPublish else { return false }
        return endsAt <= Int(scheduleAt.timeIntervalSince1970) + 60
    }

    /// True when the composer has enough content to publish. Drives the
    /// Why Publish is greyed out, or nil when it isn't. The reason lives
    /// **on the button** (the `RecipeComposeView` pattern): a silently
    /// disabled button reads as broken. Mirrors `validate()`, including the
    /// upload-in-flight case, so the button never enables onto a tap that
    /// would error. Same register as the recipe form's copy.
    var publishBlocker: String? {
        // Uploads first, in every mode: the poll toggle does not clear
        // attachments, so a poll can be enabled mid-upload and must wait too.
        let uploading = uploadProgress != nil || attachments.contains(where: { $0.url == nil })
        if uploading { return "Wait for uploads to finish." }
        let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
        if pollEnabled {
            let nonBlank = pollOptions
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            if trimmed.isEmpty { return "Add a question." }
            if nonBlank.count < 2 { return "Add at least 2 options." }
            if pollClosesBeforeScheduledPublish { return "Move the poll's closing time later." }
            return nil
        }
        if galleryMode {
            return attachments.isEmpty ? "Add a photo." : nil
        }
        // A quote is the attachment here: it renders in the preview with no
        // text, but a bare quote is not a post — it needs a comment first.
        if case .quote = mode, trimmed.isEmpty { return "Add a comment." }
        if trimmed.isEmpty && attachments.isEmpty { return "Write something or add a photo." }
        return nil
    }

    /// Publish button's enabled state — `publishBlocker` says why when false.
    var canPublish: Bool { publishBlocker == nil }

    // MARK: - Internals

    private func validate() -> String? {
        if let message = DraftFormat.audienceMessage(carriedTags) { return message }
        if pollEnabled {
            let nonBlank = pollOptions
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            if nonBlank.count < 2 { return "Add at least 2 poll options." }
            if nonBlank.count > 10 { return "Maximum 10 poll options." }
            let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { return "Add a poll question." }
            if pollClosesBeforeScheduledPublish { return Self.pollClosesBeforePublishMessage }
            return nil
        }
        if galleryMode {
            if attachments.isEmpty || attachments.contains(where: { $0.url == nil }) {
                return "Add at least one image or video."
            }
        } else {
            let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
            if attachments.contains(where: { $0.url == nil }) { return "Wait for uploads to finish." }
            if trimmed.isEmpty && attachments.isEmpty { return "Type something first." }
        }
        return nil
    }

    /// What the opened draft carried goes out with the post, except the tags
    /// that are only for drafts.
    func tagsForPublish(_ tags: [[String]], content: String) -> [[String]] {
        DraftFormat.published(DraftFormat.adding(carriedTags, to: tags, content: content))
    }

    private func runPublishPipeline() async {
        isPublishing = true
        defer { isPublishing = false }

        // Private-reply branch: skip the public kind-1 pipeline entirely. We
        // also skip PoW (gift wraps don't benefit from spam mining the same
        // way). A private reply cannot be scheduled (the scheduler takes no
        // kind-1059 wraps), and one with a schedule time set is never sent
        // immediately: `publishRoute` blocks it. The rumor body goes through
        // `composeNoteContent` like every other publish path, so attachments
        // ride the same slots.
        switch publishRoute {
        case .blocked(let reason):
            lastError = reason
            return
        case .privateReply:
            if case .reply(let parent, let root) = mode {
                await runPrivateReplyPipeline(parent: parent, root: root)
            }
            return
        case .schedule, .now:
            break
        }

        let kind = determineKind()
        let materialized = materializeMentions(content)
        let tagHints = await resolveTagRelayHints()
        // A length counts from now, not from when it was picked or the draft opened.
        if let pollLength { pollEndsAt = NostrClock.now() + pollLength }
        let quoteHints = quoteRelayHintsForUri(primaryHint: tagHints.quoteHint)
        let postContent = bodyForPublish(kind: kind, materialized: materialized, quoteRelayHints: quoteHints)
        let tags = tagsForPublish(
            buildBaseTags(kind: kind, materializedContent: materialized, relayHints: tagHints), content: postContent
        )

        // Scheduled posts go to the scheduler API synchronously — the sheet
        // stays open until it answers. PoW + scheduling don't mix (mining
        // mutates `created_at`), so PoW is silently skipped here.
        if let scheduleTimestamp = scheduleAt.map({ Int($0.timeIntervalSince1970) }) {
            await runScheduledPublish(
                kind: kind, tags: tags, content: postContent, createdAt: scheduleTimestamp
            )
            return
        }

        if await isUnderRecipe(tags: tags) {
            await runRecipeComment(kind: kind, tags: tags, content: postContent)
            return
        }

        // Normal post: hand off to PostPublisher so the sheet can dismiss
        // immediately while mining + broadcasting run in the background. The
        // snapshot travels with the draft so a rejected or stopped publish can
        // put the composer back the way the user left it.
        let createdAt = NostrClock.now()
        let relayTargets = await resolvePublishRelays(tags: tags)
        let snapshot = autosaveRestoreSnapshot()
        // Empty the bucket here rather than in the sheet's `onDisappear`: the
        // publisher can fail (and restore the draft) before the dismissal
        // animation finishes, and a later clear would wipe the restore.
        clearForHandOff()
        let draft = PreparedDraft(
            kind: kind,
            tags: tags,
            createdAt: createdAt,
            content: postContent,
            signingKeypair: signingKeypair,
            powEnabled: powEnabled,
            powDifficulty: powDifficulty,
            relays: relayTargets,
            autosaveKey: autosaveKey,
            autosaveSnapshot: snapshot,
            draftsToClear: takeDraftsToClear()
        )
        // Stand up the optimistic feed row before handing off — the sheet
        // dismisses immediately after this call, so the row needs to be in
        // the store by the time the home feed re-renders. The row dissolves
        // when the real published event arrives via `.nostrEventPublished`,
        // or flips to a failed state if PostPublisher reports an error.
        PendingPostStore.shared.start(
            content: postContent,
            tags: tags,
            pubkey: signingKeypair.pubkey,
            kind: kind
        )
        PostPublisher.shared.submit(draft)
        Haptics.shared.pulse()
        // Any non-nil id triggers the sheet's dismiss observer. The actual event
        // id isn't known yet (PoW + signing happen in the publisher), and the
        // existing observers that key off `publishedEventId` don't read it.
        publishedEventId = "handed-off"
    }

    // MARK: - Recipe comments

    /// The text can't be changed, or made private, while it's being sent as a comment.
    var isCommentInFlight: Bool { isPublishing && recipeComments && nip22ReplyTags() != nil }

    /// Whether this reply is a comment on the recipe itself.
    var isRecipeReply: Bool {
        guard recipeComments, case .reply(let parent, _) = mode else { return false }
        return Nip22.buildRecipeCommentTags(on: parent) != nil
    }

    /// Whether these tags put the comment somewhere under a recipe. An article has the same
    /// kind of address, so what's on the phone decides; if it isn't here, it counts as a
    /// recipe, which only means the composer waits for a relay.
    private func isUnderRecipe(tags: [[String]]) async -> Bool {
        guard recipeComments, nip22ReplyTags() != nil,
              let address = tags.first(where: { $0.count >= 2 && $0[0] == "A" }).flatMap({ Nip18.parseCoordinate($0[1]) }),
              address.kind == RecipeParser.recipeKind else { return false }
        if isRecipeReply { return true }
        guard let article = await storedArticle(address.pubkey, address.dTag) else { return true }
        return RecipeParser.isRecipe(article)
    }

    static let commentNotSentMessage = "Your comment wasn't sent. Your text is still here."

    /// The sheet stays open until a relay has the comment. Until then nothing says it was
    /// posted, and the text stays.
    private func runRecipeComment(kind: Int, tags: [[String]], content: String) async {
        let comment = RecipeCommentSender.Comment(
            keypair: signingKeypair, kind: kind, tags: tags, content: content,
            relays: await resolvePublishRelays(tags: tags), powDifficulty: powEnabled ? powDifficulty : nil
        )
        let outcome = await commentSender.send(comment) { [self] attempts in
            isMining = attempts != nil
            miningAttempts = attempts ?? 0
        }
        switch outcome {
        case .stopped:
            return
        case .notSent:
            lastError = Self.commentNotSentMessage
        case .sent(let event):
            clearLocalAutosave()
            publishedEventId = event.id
            Haptics.shared.pulse()
            // Saved first, as `PostPublisher` does: who hears about it may look it up.
            await EventStore.shared.persist([event])
            NotificationCenter.default.post(name: .nostrEventPublished, object: nil, userInfo: ["event": event])
            await clearDraftOnPublish()
        }
    }

    /// The toast shown when the composer finishes in-sheet. A scheduled post
    /// has not been posted, so it never says "Posted": it says when it will be.
    var publishToastMessage: String {
        if let scheduleAt {
            return Self.scheduledToastMessage(for: scheduleAt)
        }
        switch mode {
        case .reply: return "Reply sent"
        case .quote: return "Quote posted"
        case .new: return pollEnabled ? "Poll posted" : "Posted"
        }
    }

    /// "Scheduled for Nov 27, 2026 at 9:00 AM" — the More sheet's wording.
    static func scheduledToastMessage(for date: Date) -> String {
        "Scheduled for " + date.formatted(date: .abbreviated, time: .shortened)
    }

    /// Where Publish goes, decided in one place so the private-reply rule
    /// has a test that never sends anything.
    enum PublishRoute: Equatable {
        /// Gift-wrapped, sent now.
        case privateReply
        /// Signed for this time and handed to the scheduler API.
        case schedule(at: Int)
        /// Nothing is sent; the reason is shown.
        case blocked(String)
        /// The normal publish.
        case now
    }

    var publishRoute: PublishRoute {
        if let message = DraftFormat.audienceMessage(carriedTags) { return .blocked(message) }
        if case .reply = mode, isPrivate {
            // Never "send it now anyway": the person asked for a later time.
            return scheduleAt == nil ? .privateReply : .blocked(Self.privateScheduleConflictMessage)
        }
        if let scheduleAt { return .schedule(at: Int(scheduleAt.timeIntervalSince1970)) }
        return .now
    }

    /// Sign the post for its publish time and hand it to the scheduler API
    /// (`ScheduleApi`, through `ScheduleSubmitting`). On any failure the
    /// composer stays open with everything in it and says what happened.
    private func runScheduledPublish(kind: Int, tags: [[String]], content: String, createdAt: Int) async {
        let submitter: any ScheduleSubmitting = scheduleSubmitter ?? ScheduleSubmitter.live
        let keypair = signingKeypair

        let event: NostrEvent
        if let held = heldScheduledEvent,
           createdAt > NostrClock.now() + ScheduleApi.signMinLeadSeconds,
           ScheduleRetry.isSamePost(held, kind: kind, tags: tags, content: content,
                                    publishAt: createdAt, pubkey: keypair.pubkey) {
            // The same post again after a failed request: the same signed
            // event, so an attempt that did land is recognized, not doubled.
            event = held
        } else {
            heldScheduledEvent = nil
            switch await submitter.sign(kind: kind, tags: tags, content: content,
                                        publishAt: createdAt, keypair: keypair) {
            case .success(let signed):
                event = signed
            case .failure(let failure):
                lastError = failure.message
                return
            }
        }

        switch await submitter.send(event, keypair: keypair) {
        case .success:
            heldScheduledEvent = nil
            publishedEventId = event.id
            clearLocalAutosave()
            await clearDraftOnPublish()
            Haptics.shared.pulse()
        case .failure(let failure):
            heldScheduledEvent = failure.keepsSignedEvent ? event : nil
            lastError = failure.message
        }
    }

    /// Send a private reply via NIP-17 gift wrap. Bypasses the public kind-1
    /// publish path entirely — the synthetic rumor event is delivered to the
    /// recipient's + sender's DM relays only. The local thread / notification
    /// surfaces pick up the rumor via `PrivateInteractionRouter` (on echo) and
    /// via the `.nostrEventPublished` broadcast the publisher emits.
    private func runPrivateReplyPipeline(parent: NostrEvent, root: NostrEvent?) async {
        let materialized = Self.trimTrailingBlankLines(materializeMentions(content))
        let body = appendQuoteUri(to: AttachmentModel.composeNoteContent(text: materialized, media: attachments))

        // Build the rumor's extra tag set: mentions, pubkey refs from inline
        // nostr URIs, hashtags, and the client tag. NIP-10 e/p tags are added
        // inside the publisher via `Nip10.buildReplyTags` — passing them here
        // would just be deduplicated against the canonical set.
        var extras: [[String]] = []
        var existingP = Set<String>()
        for tag in Nip10.buildReplyTags(replyTo: parent, relayHint: "", root: root) where tag.count >= 2 && tag[0] == "p" {
            existingP.insert(tag[1])
        }
        for mention in mentions where !existingP.contains(mention.pubkey) {
            extras.append(["p", mention.pubkey])
            existingP.insert(mention.pubkey)
        }
        for pk in extractProfilePubkeys(materialized) where !existingP.contains(pk) {
            extras.append(["p", pk])
            existingP.insert(pk)
        }
        for tag in hashtags { extras.append(["t", tag]) }
        extras.append(contentsOf: EmojiShortcode.emojiTags(in: body))
        if let clientTag = NostrEvent.clientTagIfEnabled() { extras.append(clientTag) }

        do {
            let synthetic = try await PrivateReplyPublisher.send(
                keypair: keypair,
                parent: parent,
                root: root,
                content: body,
                extraTags: tagsForPublish(extras, content: body)
            )
            clearLocalAutosave()
            // Drafts and private replies don't mix — but if a user toggled
            // private on top of a draft-restored composer, surface the same
            // post-publish cleanup so the draft entry doesn't linger.
            await clearDraftOnPublish()
            publishedEventId = synthetic.id
            Haptics.shared.pulse()
        } catch PrivateReplyPublisher.SendError.noRecipientRelays {
            lastError = "Recipient has no DM relays."
        } catch PrivateReplyPublisher.SendError.noOwnRelays {
            lastError = "Add a DM relay in settings to send private replies."
        } catch PrivateReplyPublisher.SendError.wrapFailed {
            lastError = "Failed to encrypt the private reply."
        } catch let PrivateReplyPublisher.SendError.publishFailed(recipientTried, ownTried) {
            lastError = "No relay accepted the private reply (tried \(recipientTried) recipient relays, \(ownTried) own relays). Check the Xcode console for per-relay rejection reasons."
        } catch {
            lastError = "Failed to send private reply: \(error)"
        }
    }

    /// NIP-22 tag set for this compose session, or nil when the reply isn't
    /// answering a comment (of either root form — external `I` or event
    /// `E`/`A`) or, with `recipeComments`, a recipe. A single derivation from the same inputs (`mode`, poll /
    /// gallery state) that both `determineKind` and `buildBaseTags` consult,
    /// so the kind and the tags can never disagree — a kind-1111 carrying
    /// NIP-10 `e`/`p` tags (or a kind-1 carrying `I`/`K`) would be malformed
    /// either way. It is recomputed on each access; nothing is cached.
    private func nip22ReplyTags(
        relayHint: String = "",
        rootRelayHint: String? = nil
    ) -> [[String]]? {
        guard !pollEnabled, !galleryMode else { return nil }
        guard case .reply(let parent, _) = mode else { return nil }
        if let tags = Nip22.buildReplyTags(to: parent, relayHint: relayHint, rootRelayHint: rootRelayHint) {
            return tags
        }
        return recipeComments ? Nip22.buildRecipeCommentTags(on: parent, relayHint: relayHint) : nil
    }

    /// Internal (not private) so `ComposeReplyKindTests` can assert the
    /// published kind directly — the alternative is a full signing +
    /// broadcast round-trip.
    func determineKind() -> Int {
        if pollEnabled {
            return isZapPoll ? Nip69.kindZapPoll : Nip88.kindPoll
        }
        // NIP-22 forbids answering a comment with a kind-1: the reply has to
        // stay kind-1111 so it keeps the parent's root scope — the thing
        // every comment-aware client uses to find the branch again.
        if nip22ReplyTags() != nil { return Nip22.kindComment }
        return galleryMode ? Self.galleryKind(for: attachments) : 1
    }

    /// Pictures, or a video whose orientation comes from the first one.
    private static func galleryKind(for attachments: [ComposeAttachment]) -> Int {
        guard let video = attachments.first(where: { $0.isVideo }) else { return Nip68.kindPicture }
        return Nip71.kindFor(width: Int(video.dim.width), height: Int(video.dim.height))
    }

    /// For regular notes the body is `AttachmentModel.composeNoteContent` —
    /// the prose, a blank line, then one attachment URL per line in
    /// `attachments` order (the single authoritative ordering). For gallery
    /// events the body is just the caption — upload URLs ride in `imeta`
    /// tags instead.
    private func bodyForPublish(
        kind: Int,
        materialized: String,
        quoteRelayHints: [String] = []
    ) -> String {
        let trimmed = Self.trimTrailingBlankLines(materialized)
        switch kind {
        case Nip68.kindPicture, Nip71.kindVideoHorizontal, Nip71.kindVideoVertical:
            return trimmed
        default:
            return appendQuoteUri(
                to: AttachmentModel.composeNoteContent(text: trimmed, media: attachments),
                quoteRelayHints: quoteRelayHints
            )
        }
    }

    /// Drop blank lines left at the end of the buffer before the note goes
    /// out. `ContentParser` collapses these when rendering, but that only
    /// helps readers on this client — every other client shows the padding as
    /// real empty lines, so it shouldn't leave here in the first place.
    ///
    /// Trailing only. Spacing *between* paragraphs is the author's to choose,
    /// and rewriting the middle of someone's post on publish is a different
    /// thing entirely from tidying its end. Drafts are also left alone: that
    /// buffer is still being typed in.
    nonisolated static func trimTrailingBlankLines(_ s: String) -> String {
        var out = s
        while let last = out.last,
              last == "\n" || last == "\r" || last == " " || last == "\t" {
            out.removeLast()
        }
        return out
    }

    /// #137's described-only builder, now a thin wrapper over the shared
    /// `AttachmentModel` module (which adds the per-URL dedupe and the
    /// grapheme-cluster cap on top of the same tag shape).
    static func imetaTagsForDescribedAttachments(_ attachments: [ComposeAttachment]) -> [[String]] {
        AttachmentModel.imetaTags(for: attachments)
    }

    /// Parse `imeta` tags from a draft into `ComposeAttachment` entries. Mirror of
    /// `AttachmentModel.draftImetaTags`: each tag's `url`, `alt`, `m`, `dim`, `x`,
    /// `duration` sub-entries become attachment fields.
    static func parseImetaAttachments(tags: [[String]]) -> [ComposeAttachment] {
        tags.compactMap { tag in
            guard tag.first == "imeta", tag.count > 1 else { return nil }
            var url: String? = nil
            var mime: String? = nil
            var dim: CGSize = .zero
            var hash: String? = nil
            var durationSec: Int? = nil
            var alt: String? = nil
            for entry in tag.dropFirst() {
                if let value = entry.split(separator: " ", maxSplits: 1).last.map(String.init) {
                    if entry.hasPrefix("url ") { url = value }
                    else if entry.hasPrefix("alt ") {
                        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
                        alt = trimmed.isEmpty ? nil : trimmed
                    }
                    else if entry.hasPrefix("m ") { mime = value }
                    else if entry.hasPrefix("dim ") {
                        let parts = value.split(separator: "x")
                        if parts.count == 2, let w = Double(parts[0]), let h = Double(parts[1]) {
                            dim = CGSize(width: w, height: h)
                        }
                    }
                    else if entry.hasPrefix("x ") { hash = value }
                    else if entry.hasPrefix("duration ") { durationSec = Int(value) }
                }
            }
            guard let url else { return nil }
            return ComposeAttachment(
                id: UUID(),
                url: url,
                mime: mime ?? "image/jpeg",
                dim: dim,
                durationSec: durationSec,
                sha256Hex: hash,
                localBytes: nil,
                altText: alt,
            )
        }
    }

    /// In `.quote` mode the embedded `nostr:nevent…` reference is hidden from the
    /// editor and spliced onto the end of the body at publish time, so the user
    /// types their commentary in an empty composer instead of around a 60-char URI.
    private func appendQuoteUri(to body: String, quoteRelayHints: [String] = []) -> String {
        guard case .quote(let event) = mode, !isQuoted(event, in: body) else { return body }
        return Nip18.appendQuoteUri(content: body, quoting: event, relayHints: quoteRelayHints)
    }

    private func quoteRelayHintsForUri(primaryHint: String) -> [String] {
        guard case .quote(let event) = mode else { return [] }
        return RelayHintResolver.publicHints(
            forEventId: event.id,
            authorPubkey: event.pubkey,
            primaryHint: primaryHint,
            limit: 2
        )
    }

    private func cachedTagRelayHints() -> ResolvedTagHints {
        switch mode {
        case .new:
            return ResolvedTagHints()
        case .reply(let parent, let root):
            let parentHint = RelayHintResolver.cachedHint(
                forEventId: parent.id,
                authorPubkey: parent.pubkey,
                fallbackHint: restoredParentRelayHint
            )
            let rootHint: String?
            if Nip22.isComment(parent) {
                if let upstream = Nip22.rootRelayHint(of: parent) {
                    rootHint = upstream
                } else if let rootEventId = Nip22.rootEventId(of: parent) {
                    let hint = RelayHintResolver.cachedHint(
                        forEventId: rootEventId,
                        authorPubkey: Nip22.rootAuthor(of: parent),
                        fallbackHint: restoredRootRelayHint
                    )
                    rootHint = hint.isEmpty ? nil : hint
                } else if let rootCoord = Nip22.rootAddress(of: parent) {
                    let rootAuthor = Nip22.rootAuthor(of: parent) ?? Nip18.parseCoordinate(rootCoord)?.pubkey
                    let hint = RelayHintResolver.cachedHint(
                        forEventId: "",
                        authorPubkey: rootAuthor,
                        fallbackHint: restoredRootRelayHint
                    )
                    rootHint = hint.isEmpty ? nil : hint
                } else {
                    rootHint = nil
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
                        rootHint = upstream
                    } else {
                        let rootAuthor: String? = {
                            if let root, root.id == rootId, !root.pubkey.isEmpty { return root.pubkey }
                            return Nip10.rootAuthorPubkey(of: parent)
                        }()
                        let hint = RelayHintResolver.cachedHint(
                            forEventId: rootId,
                            authorPubkey: rootAuthor,
                            fallbackHint: restoredRootRelayHint
                        )
                        rootHint = hint.isEmpty ? nil : hint
                    }
                } else {
                    rootHint = nil
                }
            }
            return ResolvedTagHints(parentHint: parentHint, rootHint: rootHint, quoteHint: "")
        case .quote(let q):
            let quoteHint = RelayHintResolver.cachedHint(
                forEventId: q.id,
                authorPubkey: q.pubkey,
                fallbackHint: restoredQuoteRelayHint
            )
            return ResolvedTagHints(parentHint: "", rootHint: nil, quoteHint: quoteHint)
        }
    }

    private func resolveTagRelayHints() async -> ResolvedTagHints {
        switch mode {
        case .new:
            return ResolvedTagHints()
        case .reply(let parent, let root):
            let resolved = await RelayHintResolver.resolveReplyHints(
                parent: parent,
                root: root,
                fallbackParentHint: restoredParentRelayHint,
                fallbackRootHint: restoredRootRelayHint
            )
            return ResolvedTagHints(
                parentHint: resolved.parentHint,
                rootHint: resolved.rootHint,
                quoteHint: ""
            )
        case .quote(let q):
            let quoteHint = await RelayHintResolver.resolveHint(
                for: q,
                fallbackHint: restoredQuoteRelayHint
            )
            return ResolvedTagHints(parentHint: "", rootHint: nil, quoteHint: quoteHint)
        }
    }

    /// Content as it would appear in the published note, including any spliced
    /// attachment URLs and `nostr:` mention URIs. Used by the live preview card
    /// so pasted/uploaded images render inline (even though the URLs no longer
    /// live in `content`) and tagged usernames render as pills rather than raw
    /// `@displayName` text.
    var previewContent: String {
        bodyForPublish(kind: determineKind(), materialized: materializeMentions(content))
    }

    /// Warm `LinkPreviewService`'s cache for every standalone link in the
    /// post being written. The composer preview panel renders links as
    /// plain text (`showLinkPreviews: false`), but once the note is
    /// published it shows full preview cards in the feed/thread — doing
    /// the OG fetch while the user is still composing means those cards
    /// paint from cache on first render instead of flashing a spinner.
    /// Debounced ~800ms so mid-typing URL fragments don't trigger wasted
    /// fetches; the service itself dedupes the rest.
    func prefetchSocialPreviews() {
        socialPreviewPrefetchTask?.cancel()
        let body = previewContent
        socialPreviewPrefetchTask = Task {
            try? await Task.sleep(for: .milliseconds(800))
            guard !Task.isCancelled else { return }
            let segments = ContentParser.parse(content: body, tags: [])
            for case .link(let url) in segments {
                LinkPreviewService.shared.prefetch(url)
            }
        }
    }

    /// Replace each `@displayName` token with `nostr:nprofile1...` (per stored mentions).
    private func materializeMentions(_ source: String) -> String {
        var out = source
        for mention in mentions {
            guard let bytes = Hex.decode(mention.pubkey) else { continue }
            guard let nprofile = Nip19.nprofileEncode(pubkey32: Array(bytes)) else { continue }
            let needle = "@\(mention.displayName)"
            // Replace *every* occurrence, not just the first — a user can
            // copy a pill within the composer and end up with multiple
            // `@displayName` tokens for the same mention. Each one should
            // materialize to its own `nostr:nprofile1...` URI so the
            // preview / final event sees the same `.nostrProfile` segment
            // count, and so subsequent pastes don't degrade to plain text
            // on publish.
            out = out.replacingOccurrences(of: needle, with: "nostr:\(nprofile)")
        }
        // Separator pass: two pills typed back-to-back (or pasted next to
        // each other) produce `nostr:Y1nostr:Y2` in the materialized text.
        // `ContentParser`'s greedy `[a-z0-9]+` then consumes the second
        // URI's `nostr` prefix into the first match, decoding fails, and
        // the second mention falls through to plain text in the preview /
        // published event. Insert a space between adjacent URIs so the
        // parser can find the boundary cleanly. Non-greedy `+?` + a
        // lookahead is the minimum bech32 run that satisfies "followed by
        // another nostr:" — i.e. the full first URI.
        if let regex = try? NSRegularExpression(
            pattern: "(nostr:(?:note1|nevent1|npub1|nprofile1|naddr1)[a-z0-9]+?)(?=nostr:)",
            options: []
        ) {
            let ns = out as NSString
            out = regex.stringByReplacingMatches(
                in: out,
                range: NSRange(location: 0, length: ns.length),
                withTemplate: "$1 "
            )
        }
        // Separator pass. `ContentParser`'s greedy `[a-z0-9]+` after the
        // bech32 prefix runs past the end of a `nostr:nprofile1...` URI
        // and eats any contiguous lowercase letters / digits that follow
        // — e.g. user backspaces the trailing space after a pill and
        // types `tag!`, producing `nostr:Ytag!`. The decode then fails
        // on the bech32 mismatch and the whole token renders as plain
        // text in the published event. Insert a space between the URI
        // and any such blender character. We iterate the known
        // materialized URIs (exact lengths are known here) so we don't
        // have to fight the parser's greedy regex.
        for mention in mentions {
            guard let bytes = Hex.decode(mention.pubkey) else { continue }
            guard let nprofile = Nip19.nprofileEncode(pubkey32: Array(bytes)) else { continue }
            let uri = "nostr:\(nprofile)"
            var cursor = out.startIndex
            while let r = out.range(of: uri, range: cursor..<out.endIndex) {
                let nextIdx = r.upperBound
                if nextIdx < out.endIndex {
                    let c = out[nextIdx]
                    if (c >= "a" && c <= "z") || (c >= "A" && c <= "Z") || (c >= "0" && c <= "9") {
                        out.insert(" ", at: nextIdx)
                        cursor = out.index(after: nextIdx)
                        continue
                    }
                }
                cursor = nextIdx
            }
        }
        return out
    }

    /// Internal (not private) for the same reason as `determineKind`: the
    /// reply tag set is worth asserting without publishing.
    func buildBaseTags(
        kind: Int,
        materializedContent: String,
        relayHints: ResolvedTagHints? = nil,
        forDraft: Bool = false
    ) -> [[String]] {
        let effectiveHints = relayHints ?? cachedTagRelayHints()
        var tags: [[String]] = []

        // Reply / quote contextual tags.
        switch mode {
        case .new:
            break
        case .reply(let parent, let root):
            // Replying to a NIP-22 comment (either root form): copy its root
            // scope forward and point the lowercase `e`/`k`/`p` at the parent,
            // instead of NIP-10 threading. NIP-10 tags here would detach the
            // branch from the root — for an external root they can't express
            // it at all, and for an event root `#E` readers lose the reply.
            if let commentTags = nip22ReplyTags(
                relayHint: effectiveHints.parentHint,
                rootRelayHint: effectiveHints.rootHint
            ) {
                tags.append(contentsOf: commentTags)
                break
            }
            tags.append(contentsOf: Nip10.buildReplyTags(
                replyTo: parent,
                relayHint: effectiveHints.parentHint,
                root: root,
                rootRelayHint: effectiveHints.rootHint
            ))
        case .quote(let q):
            tags.append(contentsOf: Nip18.buildQuoteTags(
                event: q,
                relayHint: effectiveHints.quoteHint
            ))
        }

        // Mentioned `p` tags from inline mentions, not already present.
        var existingP = Set(tags.compactMap { $0.count >= 2 && $0[0] == "p" ? $0[1] : nil })
        for mention in mentions where !existingP.contains(mention.pubkey) {
            tags.append(["p", mention.pubkey])
            existingP.insert(mention.pubkey)
        }

        // Pre-existing nostr URIs in content -> p tags for profile refs.
        for pubkey in extractProfilePubkeys(materializedContent) where !existingP.contains(pubkey) {
            tags.append(["p", pubkey])
            existingP.insert(pubkey)
        }

        // Hashtags.
        for tag in hashtags {
            tags.append(["t", tag])
        }

        // Poll tags: NIP-88 (kind 1068) or NIP-69 zap poll (kind 6969).
        if pollEnabled {
            let nonBlank = pollOptions
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            // Where to vote and the closing time are settled when it is posted.
            let pollRelays = forDraft ? [] : topWriteRelays()
            let closesAt = forDraft ? nil : pollEndsAtForPublish
            if isZapPoll {
                let opts = nonBlank.enumerated().map { Nip69.ZapPollOption(index: $0.offset, label: $0.element) }
                tags.append(contentsOf: Nip69.buildZapPollTags(
                    options: opts,
                    valueMinimum: zapPollMinSats,
                    valueMaximum: zapPollMaxSats,
                    consensusThreshold: nil,
                    closedAt: closesAt,
                    relayUrls: pollRelays
                ))
            } else {
                let opts = nonBlank.enumerated().map {
                    Nip88.PollOption(id: forDraft ? "o\($0.offset + 1)" : Nip88.generateOptionId(), label: $0.element)
                }
                tags.append(contentsOf: Nip88.buildPollTags(
                    options: opts,
                    pollType: pollType,
                    endsAt: closesAt,
                    relayUrls: pollRelays
                ))
            }
            if forDraft { tags.append(pollEndsForDraft.tag) }
            // Poll bodies splice attachment URLs like text notes, so described
            // attachments carry their imeta `alt` the same way.
            tags.append(contentsOf: AttachmentModel.imetaTags(for: attachments))
            if explicit { tags.append(["content-warning", explicitReason]) }
            tags.append(contentsOf: EmojiShortcode.emojiTags(in: materializedContent))
            if let clientTag = NostrEvent.clientTagIfEnabled() { tags.append(clientTag) }
            return tags
        }

        // Kind-specific: imeta for gallery, content-warning for NSFW.
        if galleryMode {
            switch kind {
            case Nip68.kindPicture:
                let imeta: [Nip68.ImetaEntry] = attachments.compactMap { a in
                    guard let url = a.url else { return nil }
                    let dim = a.dim != .zero ? "\(Int(a.dim.width))x\(Int(a.dim.height))" : nil
                    return Nip68.ImetaEntry(url: url, mimeType: a.mime, dim: dim, hash: a.sha256Hex, alt: AttachmentModel.altOrNil(a.altText ?? ""))
                }
                let extra = Nip68.buildPictureTags(
                    title: nil,
                    media: imeta,
                    hashtags: [],
                    contentWarning: explicit ? explicitReason : nil
                )
                tags.append(contentsOf: extra)
            case Nip71.kindVideoHorizontal, Nip71.kindVideoVertical:
                let videos: [Nip71.VideoMeta] = attachments.compactMap { a in
                    guard let url = a.url else { return nil }
                    let dim = a.dim != .zero ? "\(Int(a.dim.width))x\(Int(a.dim.height))" : nil
                    return Nip71.VideoMeta(url: url, mimeType: a.mime, dim: dim, duration: a.durationSec, hash: a.sha256Hex, alt: AttachmentModel.altOrNil(a.altText ?? ""))
                }
                let extra = Nip71.buildVideoTags(
                    title: nil,
                    media: videos,
                    hashtags: [],
                    contentWarning: explicit ? explicitReason : nil
                )
                tags.append(contentsOf: extra)
            default:
                break
            }
        } else {
            // Text notes: one imeta tag per DESCRIBED attachment, in draft
            // order. Undescribed media contributes nothing at all — a note
            // carrying `alt ""` for every image looks described, which is
            // worse than a note carrying nothing.
            tags.append(contentsOf: AttachmentModel.imetaTags(for: attachments))
            if explicit {
                tags.append(["content-warning", explicitReason])
            }
        }

        tags.append(contentsOf: EmojiShortcode.emojiTags(in: materializedContent))

        if let clientTag = NostrEvent.clientTagIfEnabled() { tags.append(clientTag) }

        return tags
    }

    // MARK: - Suggestion pills (OnlyFood composer)

    /// A pill is selected when its tag is in the derived hashtags, whatever
    /// put it there — typed or tapped.
    func isSuggestedHashtagSelected(_ tag: String) -> Bool {
        hashtags.contains(tag.lowercased())
    }

    /// The §7.3 count as the filter applies it to this body.
    var suggestedTagCount: Int { OnlyFoodCompose.tagCount(content: content, hashtags: hashtags) }
    var suggestedTagsAtCap: Bool { OnlyFoodCompose.atCap(content: content, hashtags: hashtags) }
    var suggestedTagsOverCap: Bool { OnlyFoodCompose.overCap(content: content, hashtags: hashtags) }

    /// Selected → remove every `#tag` token from the body. Unselected →
    /// append it, unless the note is already at the cap (no-op; the pill is
    /// disabled in the row, this is the guard behind it). Goes through
    /// `updateContent` so the chips and `t` tags re-derive. Returns false
    /// only for that no-op, so a caller that then publishes can tell.
    @discardableResult
    func toggleSuggestedHashtag(_ tag: String) -> Bool {
        if isSuggestedHashtagSelected(tag) {
            updateContent(OnlyFoodCompose.removing(tag: tag, from: content))
        } else {
            guard !suggestedTagsAtCap else { return false }
            updateContent(OnlyFoodCompose.appending(tag: tag, to: content))
        }
        return true
    }

    /// Composed from OnlyFood (pills present) and nothing in the body is a
    /// food tag: the note would not appear in the feed it was written from.
    /// The composer asks before publishing; "Add #foodstr" is a tap, so
    /// nothing is added on its own.
    var needsFoodTagConfirm: Bool {
        !suggestedHashtags.isEmpty && !OnlyFoodCompose.reachesOnlyFood(hashtags: hashtags)
    }

    private func recomputeHashtags() {
        let regex = try? NSRegularExpression(pattern: "(?<![\\w])#([\\p{L}\\p{N}_]{1,64})", options: [])
        guard let regex else { hashtags = []; return }
        let range = NSRange(content.startIndex..<content.endIndex, in: content)
        var seen = Set<String>()
        var out: [String] = []
        regex.enumerateMatches(in: content, range: range) { match, _, _ in
            guard let m = match, m.numberOfRanges >= 2,
                  let r = Range(m.range(at: 1), in: content) else { return }
            let tag = String(content[r]).lowercased()
            if seen.insert(tag).inserted { out.append(tag) }
        }
        hashtags = out
    }

    /// Internal (not private) so `ComposeMentionTests` can exercise the URL
    /// guard directly — publishing a note needs a full signing round-trip.
    static func autoPrefixBareBech32(_ s: String) -> String {
        // The trailing `(?!\.[a-zA-Z])` mirrors ContentParser's npub pattern:
        // a bech32 token followed by a dot + letters is a subdomain (a Blossom
        // server like `npub1….blossom.band`), and prefixing it with `nostr:`
        // would corrupt the URL. NSDataDetector can't catch this — it doesn't
        // detect scheme-less domains as links, so the URL skip below is blind
        // to exactly the bare-URL shapes that need the exclusion.
        let pattern = "(?<![a-z0-9:./])(?<!nostr:)(nevent1|note1|nprofile1|naddr1|npub1)([a-z0-9]{20,})(?!\\.[a-zA-Z])"
        guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else { return s }
        let nsRange = NSRange(s.startIndex..<s.endIndex, in: s)
        let matches = regex.matches(in: s, range: nsRange)
        if matches.isEmpty { return s }
        // Skip tokens that appear inside a URL (e.g. ?npub=npub1... query params).
        var urlRanges: [NSRange] = []
        if let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) {
            urlRanges = detector.matches(in: s, range: nsRange).map(\.range)
        }
        var out = s
        for m in matches.reversed() {
            let insideURL = urlRanges.contains { NSIntersectionRange($0, m.range).length > 0 }
            guard !insideURL else { continue }
            guard let r = Range(m.range, in: out) else { continue }
            let token = String(out[r])
            if Nip19.decodeNostrUri(token) != nil {
                out.replaceSubrange(r, with: "nostr:\(token)")
            }
        }
        return out
    }

    private func extractProfilePubkeys(_ s: String) -> [String] {
        let pattern = "nostr:(npub1[a-z0-9]+|nprofile1[a-z0-9]+)"
        guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else { return [] }
        let range = NSRange(s.startIndex..<s.endIndex, in: s)
        var out: [String] = []
        regex.enumerateMatches(in: s, range: range) { match, _, _ in
            guard let m = match, let r = Range(m.range, in: s) else { return }
            let token = String(s[r])
            if case .profileRef(let pk, _)? = Nip19.decodeNostrUri(token) {
                out.append(pk)
            }
        }
        return out
    }

    /// Walk `content` for `nostr:nprofile1...` and `nostr:npub1...` tokens
    /// (the materialized form used in drafts and finalized event bodies),
    /// replace each with `@displayName`, and add the corresponding
    /// `InsertedMention` so the rich editor pill-styles them. Idempotent
    /// when no nostr tokens are present.
    private func rehydrateMentionsFromContent() {
        let pattern = #"nostr:(npub1[acdefghjklmnpqrstuvwxyz023456789]+|nprofile1[acdefghjklmnpqrstuvwxyz023456789]+)"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return }
        let ns = content as NSString
        let fullRange = NSRange(location: 0, length: ns.length)
        let matches = regex.matches(in: content, range: fullRange)
        guard !matches.isEmpty else { return }
        // Skip nostr: tokens that are embedded inside a URL (e.g. a relay URL
        // whose path or query string happens to contain a bech32 identifier).
        var urlRanges: [NSRange] = []
        if let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) {
            urlRanges = detector.matches(in: content, range: fullRange).map(\.range)
        }
        var rewritten = ""
        var lastEnd = 0
        var added: [String: String] = [:]   // pubkey → displayName
        for match in matches {
            rewritten += ns.substring(with: NSRange(location: lastEnd, length: match.range.location - lastEnd))
            let token = ns.substring(with: match.range)
            let insideURL = urlRanges.contains { NSIntersectionRange($0, match.range).length > 0 }
            if !insideURL, let decoded = Nip19.decodeNostrUri(token), case .profileRef(let pubkey, _) = decoded {
                let displayName: String
                if let existing = added[pubkey] {
                    displayName = existing
                } else {
                    let profile = ProfileRepository.shared.get(pubkey)
                    let raw = profile?.displayString ?? Nip19.shortNpub(hex: pubkey)
                    displayName = sanitizeDisplayName(raw)
                    added[pubkey] = displayName
                    mentions.append(InsertedMention(displayName: displayName, pubkey: pubkey))
                }
                rewritten += "@\(displayName)"
            } else {
                rewritten += token
            }
            lastEnd = match.range.upperBound
        }
        rewritten += ns.substring(from: lastEnd)
        content = rewritten
    }

    private func sanitizeDisplayName(_ name: String) -> String {
        // Replace plain spaces with non-breaking spaces so a multi-word display
        // name reads visually as a space in the editor while staying a single
        // contiguous token for the @-trigger parser. Mention-aware whitespace
        // checks (`isMentionTokenBreak`) ignore U+00A0.
        let cleaned = name.replacingOccurrences(of: " ", with: "\u{00A0}")
            .replacingOccurrences(of: "@", with: "")
        return cleaned.isEmpty ? "user" : cleaned
    }

    private func resolvePublishRelays(tags: [[String]]) async -> [String] {
        let ownWrites = await RelayListRepository.shared.getWriteRelays(signingKeypair.pubkey)
        var extraPubkeys: [String] = []
        switch mode {
        case .new:
            break
        case .reply(let parent, let root):
            extraPubkeys.append(parent.pubkey)
            if let root, !root.pubkey.isEmpty {
                extraPubkeys.append(root.pubkey)
            }
        case .quote(let q):
            extraPubkeys.append(q.pubkey)
        }

        let participants = RelayRouting.participantPubkeys(
            fromTags: tags,
            extraPubkeys: extraPubkeys,
            excluding: signingKeypair.pubkey
        )

        var participantReads: [[String]] = []
        var uncachedParticipants: [String] = []
        for pk in participants {
            if let cached = RelayListRepository.shared.cachedReadRelays(pk) {
                participantReads.append(cached)
            } else {
                uncachedParticipants.append(pk)
            }
        }

        if !uncachedParticipants.isEmpty {
            let fetched = await withTaskGroup(of: [String].self) { group in
                for pk in uncachedParticipants {
                    group.addTask {
                        await withTaskGroup(of: [String]?.self) { race in
                            race.addTask {
                                await RelayListRepository.shared.getReadRelays(pk)
                            }
                            race.addTask {
                                try? await Task.sleep(nanoseconds: 2_000_000_000)
                                return nil
                            }
                            let first = await race.next() ?? nil
                            race.cancelAll()
                            return first ?? []
                        }
                    }
                }
                var collected: [[String]] = []
                for await reads in group where !reads.isEmpty {
                    collected.append(reads)
                }
                return collected
            }
            participantReads.append(contentsOf: fetched)
        }

        return RelayRouting.composePublishRelays(
            ownWriteRelays: ownWrites,
            fallbackWriteRelays: topWriteRelays(),
            participantReadRelays: participantReads
        )
    }

    private func topWriteRelays() -> [String] {
        if let board = RelayScoreBoard.load(pubkey: signingKeypair.pubkey) {
            // The scoreboard holds every relay any follow writes to — hundreds of
            // them, junk from other people's relay lists included. Uncapped, this
            // published drafts to all of them and stamped all of them into a
            // poll's `relay` tags: one such poll went out at 21.5 KB with 480
            // tags, among them `.onion` addresses, malformed URLs and a couple of
            // wallet-connect endpoints someone had put in their NIP-65 list.
            // Same filter-then-cap the feed pool uses; `DraftsViewModel` already
            // caps its copy of this helper at 5.
            let top = Self.capWriteRelays(board.scoredRelays.map(\.url))
            if !top.isEmpty { return top }
        }
        return ["wss://relay.primal.net", "wss://nos.lol"]
    }

    /// How many scoreboard relays a post advertises / a draft is published to.
    nonisolated static let maxAdvertisedRelays = 5

    /// The filter-then-cap behind `topWriteRelays()`, split out so the 480-tag
    /// regression has a hermetic test: `urls` is the scoreboard order (best
    /// first), the result keeps at most `maxAdvertisedRelays` of the ones a
    /// socket can actually be opened to.
    nonisolated static func capWriteRelays(_ urls: [String]) -> [String] {
        Array(urls.filter { RelayUrlValidator.isConnectable($0) }.prefix(maxAdvertisedRelays))
    }
}

extension Character {
    /// Whitespace check used by the mention / emoji trigger parser. Identical to
    /// `isWhitespace` except non-breaking space (U+00A0) is treated as part of
    /// the token, so multi-word display names that `sanitizeDisplayName` joined
    /// with NBSP stay a single `@displayName` token.
    var isMentionTokenBreak: Bool {
        if self == "\u{00A0}" { return false }
        return isWhitespace
    }
}
