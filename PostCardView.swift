import SwiftUI
import Translation

struct PostCardView: View {
    let event: NostrEvent
    let profile: ProfileData?
    let profiles: [String: ProfileData]
    var engagement: EngagementCounts? = nil
    /// When true, tapping the card body toggles the expanded details panel
    /// instead of navigating. Used by ThreadView reply rows so taps don't push
    /// a redundant ThreadRoute that just resolves back to the same thread root.
    var expandOnTap: Bool = false
    /// When true, render a tightened ancestor variant: small avatar, no action bar,
    /// no media expansion, no inner profile NavigationLink. Used by ThreadView for
    /// the chain of parent posts above the focal so the outer ThreadRoute link
    /// owns every tap on the card.
    var ancestorCompact: Bool = false
    /// When true, the timestamp in the header renders as a full date/time
    /// ("Mar 5, 2026 · 8:52 PM") instead of a relative offset. Used by
    /// ThreadView's focal row to flag it as the canonical post for the screen.
    var useAbsoluteTimestamp: Bool = false
    /// When set, overrides every other reply-count source for the action-bar
    /// chat bubble. ThreadView passes the focal's non-blocked direct-reply
    /// count so the bubble matches the visible REPLIES list — without it
    /// the engagement repo / network total would still show blocked authors.
    var forcedReplyCount: Int? = nil
    /// When false, the "Replying to @user" row is suppressed even if the
    /// event is a reply.
    var showReplyContext: Bool = true
    /// Overrides the "Replying to @user" row's text with a single name —
    /// the author of the ONE event this reply directly targets — instead
    /// of the default multi-participant list. Set by ThreadView's threaded
    /// reply rows: the connector rail already shows nesting structure, but
    /// not identity, and depth-cap folding means a reply's visual position
    /// doesn't always trace cleanly back to its parent.
    var replyToLabelOverride: String? = nil
    /// Set by the comments under a recipe. Puts "Replying to" after the author, so a
    /// screen reader says who wrote it, who it answers, and then the text; lets both
    /// names wrap; and names the reply and menu buttons.
    var inRecipeThread: Bool = false
    /// Set by ThreadView on a muted reply the reader chose to view: puts a
    /// trailing "Hide" on the "Replying to" row that re-collapses it. The row
    /// is rendered for this even when it would otherwise have no label.
    var onHideMuted: (() -> Void)? = nil
    /// When true, the card renders a lock chip in the header and hides
    /// repost / quote actions (they would re-publish the rumor id as a public
    /// kind-6 or kind-1 with `q` tag, breaking the encryption invariant).
    /// Replies, reactions, zaps, bookmarks stay visible — those can stay
    /// inside the encrypted chain, with Phase 3 routing reactions/zaps to
    /// their private equivalents.
    ///
    /// The thread sets this. Every other surface leaves it out, so the card asks for itself:
    /// read `staysPrivate`, never this.
    var isPrivate: Bool = false
    var onProfileTap: ((String) -> Void)? = nil
    var onNoteTap: ((String) -> Void)? = nil
    var onHashtagTap: ((String) -> Void)? = nil
    /// Optional escape hatches for sheets whose content raises the keyboard
    /// (emoji library's search field, ComposeView's text editor). When set,
    /// the parent view is responsible for presenting the sheet from a stable
    /// anchor — anchoring keyboard-using sheets to `PostCardView` itself
    /// causes the lazy-row recycle (triggered by the keyboard's safe-area
    /// change) to tear down and re-present the sheet in a loop on real
    /// devices. Surfaces that don't supply these fall back to PostCardView's
    /// own `.sheet(item:)` route.
    var onOpenEmojiLibrary: ((@escaping (PickedEmoji) -> Void) -> Void)? = nil
    var onOpenReplyCompose: ((_ parent: NostrEvent, _ root: NostrEvent?) -> Void)? = nil
    var onOpenQuoteCompose: ((NostrEvent) -> Void)? = nil
    @Environment(WalletStore.self) private var walletStore: WalletStore?
    @Environment(AppSettings.self) private var settings
    /// App-level composer router (reply / quote / emoji reaction). Optional so
    /// cards rendered outside the injected environment (previews, embeddings)
    /// still compile and fall back to the in-card `.sheet(item:)`. When present,
    /// it's preferred over the in-card sheet so the composer is hosted from the
    /// stable app root rather than this recyclable `LazyVStack` row. See
    /// `ComposePresenter`.
    @Environment(ComposePresenter.self) private var composePresenter: ComposePresenter?
    @State private var expanded = false
    @State private var contentExpanded = false
    /// Largest rendered height we've observed for the body's *text* runs
    /// (media excluded). Latched (only grows) so the cap stays applied once
    /// a post is known to overflow, even if a sub-pixel relayout reports a
    /// slightly smaller value on a later pass. Drives the "Show more"
    /// toggle: the collapse exists to tame long text walls, so a tall
    /// image / gallery / video must not trigger it — clipping fixed-height
    /// media by a few points only produced a toggle that revealed nothing.
    @State private var naturalTextHeight: CGFloat = 0
    @State private var showReactionPicker = false
    /// Reference-type frame tracker for the heart button. The GeometryReader
    /// background writes the heart's current global frame here on every layout
    /// pass without triggering a SwiftUI re-render of the card — `@State` only
    /// tracks the wrapper's reference identity, not mutations to its stored
    /// property. The button's tap handler reads `.frame` to decide where to
    /// anchor the reaction popover, so the value is always fresh for the
    /// heart's current scroll position.
    @State private var heartFrameTracker = HeartFrameTracker()
    @State private var reactionArrowEdge: Edge = .top
    /// Cap passed to the reaction picker's inner scroll view so the popover
    /// shrinks to whatever vertical space is actually available between the
    /// heart button and the screen edge it's anchored against. Without this,
    /// a heart placed near both top and bottom edges (notification rows, a
    /// short note pinned near a tab bar) ended up clipping the picker
    /// because the popover gave it less space than the picker's natural size.
    @State private var reactionPickerMaxHeight: CGFloat = 192
    /// Suppresses the zap button's Button tap action on the release after a
    /// long-press completed. SwiftUI's simultaneous gestures both fire by
    /// default; without this flag a long-press would open the composer AND
    /// fire the configured quick-zap amount.
    @State private var zapLongPressFired = false
    @State private var showDeleteConfirm = false
    @State private var showMuteUserConfirm = false
    /// Tap-anchored menus on the action bar. We use `Button` + `.popover`
    /// instead of SwiftUI's `Menu` because `Menu`'s label runs a baked-in
    /// UIKit press animation that scales/shifts the icon every time it's
    /// tapped — disable-able only by giving up `Menu` itself. `.popover`
    /// with `.presentationCompactAdaptation(.popover)` keeps the
    /// anchored-popup feel without animating the launching icon.
    @State private var showRepostMenu = false
    @State private var showOverflowMenu = false
    /// True when the user tapped Zap but no wallet is configured. Surfaces a
    /// confirmation prompt that can launch the Wallet tab to set one up.
    @State private var showWalletSetupPrompt = false
    /// Cached pubkey + display name of the user about to be muted, captured
    /// when the menu item is tapped so the confirmation dialog has stable
    /// values to render and act on regardless of whether the underlying
    /// PostCardView re-renders during the dialog.
    @State private var muteCandidate: MuteCandidate?
    @State private var actionAlert: ActionAlert?

    private struct MuteCandidate: Equatable {
        let pubkey: String
        let displayName: String
        let context: BlockContext
    }
    /// Single source of truth for every body-level sheet on the card. Stacking
    /// multiple `.sheet(isPresented:)` modifiers on the same view is a known
    /// SwiftUI antipattern that loops on real devices — a sheet's `dismiss()`
    /// races with sibling presentations and the binding flips back, repeatedly
    /// reopening the just-published reply / zap. One `.sheet(item:)` keyed on
    /// this enum sidesteps the conflict.
    @State private var activeSheet: ActiveSheet?

    private enum ActiveSheet: Identifiable {
        case addToList
        case quoteCompose
        case replyCompose
        case emojiLibrary
        case noteReview

        var id: Int {
            switch self {
            case .addToList: return 1
            case .quoteCompose: return 2
            case .replyCompose: return 3
            case .emojiLibrary: return 4
            case .noteReview: return 5
            }
        }
    }
    @State private var zapPollOptionIndex: Int? = nil
    @State private var noteListRepo = NoteListRepository.shared
    @State private var sourceTracker = NoteSourceTracker.shared
    @State private var engagementRepo = EngagementRepository.shared
    @State private var zapStore = ZapAnimationStore.shared
    @State private var translationRepo = TranslationRepository.shared
    /// Whether the translated text (vs the original) is shown once a
    /// translation is done. Toggled from the overflow menu; mirrors Android
    /// wisp's local `showTranslation` state in PostCard.
    @State private var showTranslation = true
    /// Drives the `.translationTask` on the card root. Set by
    /// `startTranslation` (menu tap) or the auto-translate task; the
    /// view-bound session it creates performs the actual translation.
    @State private var translationConfig: TranslationSession.Configuration?
    /// Inner kind-1 fetched for a kind-6 repost whose `content` is empty
    /// (NIP-18 tag-only form). The JSON-embedded variant resolves
    /// synchronously inside `resolveRepost()`; this state covers reposts
    /// that only carry an `e` tag, where the inner note has to come from
    /// the local EventStore or — failing that — a relay. Populated by the
    /// `.task` below via `QuotedNoteCache` and read back through
    /// `resolveRepost()` so the row re-renders with the real content.
    @State private var resolvedInnerFromStore: NostrEvent?
    /// Drives the fetch retry loop for tag-only reposts. 0 = first try
    /// (cache + e-tag hint + a small default relay set); 1+ = broader
    /// retry that also blends in the user's outbox-scored relays. Mirrors
    /// `QuotedNoteView.attempt`.
    @State private var innerFetchAttempt: Int = 0
    /// True after the broader retry came back empty. Flips the placeholder
    /// from "Loading reposted note…" to "Reposted note unavailable" with a
    /// tap-to-retry button.
    @State private var innerFetchFailed: Bool = false

    /// Height at which a post body is collapsed. ~66% of screen height gives
    /// enough context without dominating the feed.
    private static var longPostCollapsedHeight: CGFloat {
        UIScreen.main.bounds.height * 0.66
    }
    /// Minimum overflow required before "Show more" appears. Posts that
    /// exceed the collapsed cap by less than this render at full height
    /// instead of being clipped for a trivial amount of hidden content.
    /// ~5 lines of body text — meaningful enough to be worth a tap.
    private static let longPostMinOverflow: CGFloat = 72
    /// Character count above which a body is treated as long regardless of
    /// its measured text height. A 600+ char post wraps to ~12 lines —
    /// well under the 66%-screen cap — so the height measurement alone
    /// would never trigger "Show more". Matches QuotedNoteView's threshold.
    private static let longPostCharThreshold = 600
    /// Collapsed height for a char-long text body. Smaller than the
    /// screen-height cap so "Show more" actually hides something on a
    /// pure text post that wraps shorter than the media cap.
    private static let longPostTextCollapsedHeight: CGFloat = 280
    /// Visible height of trailing media when the body is collapsed. Shows
    /// the top sliver of a video poster / image grid so the user can tell
    /// media exists below the "Show more" toggle without it dominating
    /// the row. Tap "Show more" to reveal the full media at natural size.
    private static let mediaPeekHeight: CGFloat = 80

    private struct ActionAlert: Identifiable {
        let id = UUID()
        let title: String
        let message: String
    }

    private var myPubkey: String? { NostrKey.load()?.pubkey }
    private var activeUserIsWatchOnly: Bool {
        guard let kp = NostrKey.load() else { return false }
        return NostrKey.isWatchOnly(pubkey: kp.pubkey)
    }

    /// The single Cheffy Note Review eligibility source feeding both the
    /// overflow-menu entry and the adaptive inline slot: the flag, an image
    /// detected in the (inner, for reposts) note by the server-parity
    /// detector, and an account that can sign. Watch-only sees nothing —
    /// the action row is already hidden for them; the menu is not, so the
    /// check is explicit here (Android finding 0.4).
    ///
    /// Also required: a loaded key that can sign (a missing key is not
    /// "not watch-only"), a public row (`isPrivate` decrypted NIP-17 rows
    /// must never be uploaded to the endpoint or replied to publicly), and
    /// a kind-1 target (the feed also renders polls / gallery events here).
    private var noteReviewEligible: Bool {
        guard let keypair = NostrKey.load(), Signer.canSign(keypair),
              !NostrKey.isWatchOnly(pubkey: keypair.pubkey) else { return false }
        let target = resolveRepost().event
        return !staysPrivate
            && target.kind == 1
            && !SensitivePosts.shared.isCovered(target)
            && NoteReviewTrigger.isEligible(noteContent: target.content)
    }

    /// Open the Note Review sheet from the stable root when a presenter is
    /// in the environment (the draft editor raises the keyboard — see
    /// `ComposePresenter`); the in-card `.sheet(item:)` is the fallback for
    /// hosts without one.
    private func openNoteReview() {
        let target = resolveRepost().event
        if let composePresenter {
            composePresenter.openNoteReview(NoteReviewPresentation(
                parent: target,
                imageUrls: NoteReviewTrigger.eligibleImageUrls(noteContent: target.content),
                onViewReply: { reply in onNoteTap?(reply.id) }
            ))
        } else {
            activeSheet = .noteReview
        }
    }

    /// Measured width of the action row, for `NoteReviewTrigger.meetsInlineWidth`.
    @State private var actionRowWidth: CGFloat = 0

    /// Event id reactions and reposts target — the inner note for kind-6
    /// reposts, otherwise the post's own id.
    private var displayEventId: String { resolveRepost().event.id }

    /// This is a private reply, on whichever screen and under whichever account it's shown.
    private var staysPrivate: Bool {
        isPrivate || PrivateInteractionStore.shared.contains(displayEventId)
    }

    /// Per-event observable box. Accessing this creates a SwiftUI tracking dependency
    /// only on this card's box, not on the entire EngagementRepository dict.
    private var repoBox: EngagementBox { engagementRepo.box(for: displayEventId) }

    /// All reactions the current user has placed on this post, repo first so
    /// optimistic reactions reflect immediately, deduped by emoji.
    private var myReactors: [Reactor] {
        guard let me = myPubkey else { return [] }
        var seen = Set<String>()
        var result: [Reactor] = []
        for r in repoBox.counts.reactors where r.pubkey == me {
            if seen.insert(r.emoji).inserted { result.append(r) }
        }
        for r in (engagement?.reactors ?? []) where r.pubkey == me {
            if seen.insert(r.emoji).inserted { result.append(r) }
        }
        return result
    }
    private var myReactor: Reactor? { myReactors.first }
    private var iReactedEmoji: String? { myReactor?.emoji }
    /// Picker keys the user has already reacted with, normalized so legacy
    /// NIP-25 "+"/"" reactions match the ❤️ picker cell.
    private var myReactedKeys: Set<String> {
        Set(myReactors.map { Self.normalizeReactionKey($0.emoji) })
    }

    /// Map legacy NIP-25 `+` / empty content to the ❤️ picker key; otherwise
    /// pass the emoji / `:shortcode:` key through unchanged.
    private static func normalizeReactionKey(_ raw: String) -> String {
        (raw == "+" || raw.isEmpty) ? "\u{2764}\u{FE0F}" : raw
    }
    private var iReposted: Bool {
        guard let me = myPubkey else { return false }
        if repoBox.counts.reposters.contains(me) { return true }
        return engagement?.reposters.contains(me) == true
    }
    private var iZapped: Bool {
        guard let me = myPubkey else { return false }
        if repoBox.counts.zappers.contains(where: { $0.pubkey == me }) { return true }
        return engagement?.zappers.contains(where: { $0.pubkey == me }) == true
    }

    /// Engagement counts merged across the parent-passed `engagement` and the
    /// shared optimistic state in `EngagementRepository`. Keeps reaction /
    /// repost counters in sync with `iReactedEmoji` / `iReposted` so the
    /// number bumps the moment the user reacts in any view, not just the feed.
    private var resolvedReactionCount: Int {
        max(engagement?.reactions ?? 0, repoBox.counts.reactions)
    }
    private var resolvedRepostCount: Int {
        max(engagement?.reposts ?? 0, repoBox.counts.reposts)
    }
    /// The user's reacted emoji as a displayable Unicode character, or nil for shortcode
    /// reactions (which the heart action renders as an inline image instead) or no
    /// reaction. Maps the legacy NIP-25 `+` / empty content to ❤️.
    private var displayReactedEmoji: String? {
        guard let raw = iReactedEmoji else { return nil }
        if raw == "+" || raw.isEmpty { return "\u{2764}\u{FE0F}" }
        if raw.hasPrefix(":") && raw.hasSuffix(":") && raw.count > 2 { return nil }
        return raw
    }
    /// `(shortcode, url)` for the user's reaction when it's a NIP-30 custom emoji and
    /// the reactor included the matching `["emoji", shortcode, url]` tag.
    private var displayReactedCustomEmoji: (shortcode: String, url: String)? {
        guard let raw = iReactedEmoji,
              raw.hasPrefix(":"), raw.hasSuffix(":"), raw.count > 2,
              let url = myReactor?.customEmojiUrl else { return nil }
        return (String(raw.dropFirst().dropLast()), url)
    }

    var body: some View {
        let resolved = resolveRepost()
        let displayEvent = resolved.event
        let displayProfile = resolved.profile
        // True when this is a kind-6 wrapper whose inner kind-1 hasn't been
        // resolved yet (no JSON in content + relay/store fetch still
        // pending or failed). The reposter avatar/name/timestamp, the
        // action bar, and any reply-context row are all suppressed in this
        // state — the placeholder under the banner stands in for the body.
        let isUnresolvedRepost = event.kind == 6 && displayEvent.id == event.id
        let isCovered = SensitivePosts.shared.isCovered(displayEvent)

        VStack(alignment: .leading, spacing: 0) {
            if resolved.isRepost {
                repostBanner
            }

            if !isUnresolvedRepost, showReplyContext, !inRecipeThread {
                replyingToRow(for: displayEvent)
            }

            // Header row — avatar + name + nip05 badge + badges/time. Indented
            // to align with the avatar. In ancestor-compact mode the inner
            // profile links are dropped so the outer ThreadRoute link owns
            // every tap. Skipped entirely for unresolved tag-only reposts: the
            // reposter avatar/name/timestamp would be redundant with the
            // banner and sit above the loading/missing placeholder.
            if !isUnresolvedRepost {
            HStack(alignment: .center, spacing: 12) {
                if ancestorCompact {
                    CachedAvatarView(url: displayProfile?.picture, size: 24)
                        .quickFollowOnLongPress(pubkey: displayEvent.pubkey)
                } else {
                    NavigationLink(value: ProfileRoute(pubkey: displayEvent.pubkey)) {
                        avatar(picture: displayProfile?.picture)
                    }
                    .buttonStyle(.plain)
                    .quickFollowOnLongPress(pubkey: displayEvent.pubkey)
                }

                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    // Centered as a pair rather than pinned to firstTextBaseline —
                    // the badge is an icon, not a text glyph, so baseline-aligning
                    // it against the name (as the outer row does for its other,
                    // text-based children) makes it hang low.
                    HStack(spacing: 4) {
                        Group {
                            if ancestorCompact {
                                EmojiText(
                                    displayProfile?.displayString ?? npubShort(displayEvent.pubkey),
                                    emojiMap: displayProfile?.emojiMap ?? [:],
                                    textStyle: .subheadline,
                                    weight: .semibold,
                                    color: .label,
                                    lineLimit: 1
                                )
                            } else {
                                NavigationLink(value: ProfileRoute(pubkey: displayEvent.pubkey)) {
                                    EmojiText(
                                        displayProfile?.displayString ?? npubShort(displayEvent.pubkey),
                                        emojiMap: displayProfile?.emojiMap ?? [:],
                                        textStyle: .subheadline,
                                        weight: .semibold,
                                        color: .label,
                                        lineLimit: inRecipeThread ? nil : 1
                                    )
                                }
                                .buttonStyle(.plain)
                            }
                        }

                        // Icon only — the handle itself is reserved for the
                        // profile screen so timeline/thread rows don't carry
                        // the extra clutter of a second line.
                        if !ancestorCompact, let nip05 = displayProfile?.nip05, !nip05.isEmpty {
                            Nip05Badge(nip05: nip05, pubkey: displayEvent.pubkey, showHandle: false)
                        }
                    }

                    if staysPrivate {
                        HStack(spacing: 3) {
                            Image(systemName: "lock.fill")
                                .font(.caption2)
                            Text("Private")
                                .font(.caption2.weight(.semibold))
                        }
                        .foregroundStyle(Color.zapInteractive)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(
                            Capsule().fill(Color.zapSubtleFill)
                        )
                        .accessibilityLabel("Private reply")
                    }

                    Spacer(minLength: 0)

                    let powBits = Nip13.verifyDifficulty(displayEvent)
                    if powBits >= 16 {
                        PowBadge(bits: powBits)
                    }

                    Text(useAbsoluteTimestamp
                         ? absoluteTimestamp(displayEvent.createdAt)
                         : relativeTime(from: displayEvent.createdAt))
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    if !ancestorCompact {
                        overflowMenu
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
            }

            if !isUnresolvedRepost, showReplyContext, inRecipeThread {
                replyingToRow(for: displayEvent)
            }

            // Post body — full card width, not indented under the avatar. Lets
            // long text breathe and gives the media gallery room to bleed off
            // the screen's right edge. Matches the Android client's layout.
            // Ancestor-compact mode still uses RichContentView (so npub
            // mentions resolve and inline images render) but caps the body
            // height with clipping and drops polls, top-zapper, and the
            // action bar. `onNoteTap` is forwarded so a quoted note embedded
            // inside an ancestor remains tappable — without it the inner
            // QuotedNoteView Button still consumes the touch, swallowing
            // both its own navigation AND the outer row tap.
            if isUnresolvedRepost {
                unresolvedRepostPlaceholder
            } else if ancestorCompact {
                // No height cap: the cap forced `.aspectRatio(.fit)` images to
                // shrink, which left InlineImageView's clipShape rounding the
                // empty parent frame instead of the image edges. Render at
                // natural size so corner rounding actually shows.
                //
                // Action bar is included here so the user can react, reply,
                // repost, zap, bookmark, or expand details on an ancestor
                // (parent / grand-parent) note directly from the thread view
                // without having to navigate into the ancestor's own thread.
                // Polls and the top-zapper pill stay out of compact mode
                // intentionally — those would crowd the slim ancestor row.
                VStack(alignment: .leading, spacing: 8) {
                    if isCovered {
                        SensitiveCover(event: displayEvent)
                    } else {
                        RichContentView(
                            content: displayEvent.content,
                            tags: displayEvent.tags,
                            profiles: profiles,
                            authorPubkey: displayEvent.pubkey,
                            eventId: staysPrivate ? nil : displayEvent.id,
                            onProfileTap: onProfileTap,
                            onNoteTap: onNoteTap,
                            onHashtagTap: onHashtagTap,
                            onPlainTextTap: { onNoteTap?(displayEvent.id) },
                            linksEnabled: true
                        )
                    }

                    if !activeUserIsWatchOnly { actionBar }

                    if expanded {
                        NoteDetailsPanel(
                            zappers: repoBox.counts.zappers.isEmpty ? (engagement?.zappers ?? []) : repoBox.counts.zappers,
                            reactors: repoBox.counts.reactors.isEmpty ? (engagement?.reactors ?? []) : repoBox.counts.reactors,
                            reposters: repoBox.counts.reposters.isEmpty ? (engagement?.reposters ?? []) : repoBox.counts.reposters,
                            quoters: repoBox.counts.quoters.isEmpty ? (engagement?.quoters ?? []) : repoBox.counts.quoters,
                            relays: combinedRelays(for: displayEvent.id),
                            tags: displayEvent.tags,
                            createdAt: displayEvent.createdAt,
                            kind: displayEvent.kind,
                            pollEvent: !isCovered && (displayEvent.kind == Nip88.kindPoll || displayEvent.kind == Nip69.kindZapPoll) ? displayEvent : nil,
                            profiles: profiles,
                            onProfileTap: onProfileTap,
                            onNoteTap: onNoteTap
                        )
                        .task(id: displayEvent.id) {
                            engagementRepo.fetchQuoters(
                                eventId: displayEvent.id,
                                authorPubkey: displayEvent.pubkey
                            )
                        }
                        .transition(.opacity)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 14)
                .padding(.bottom, 12)
            } else if Nip71.isVideoKind(displayEvent.kind) {
                // Addressable video (Divine shorts, 34235/34236): content is
                // empty by design, so the default note body would render a
                // blank card. Arrives via a kind-6 repost whose embedded JSON
                // is the video itself, or a direct row (search results).
                videoBody(displayEvent)
            } else if displayEvent.kind == 30023 {
                // Long-form article: render the rich preview card (hero,
                // title, summary) that taps through to the full reader,
                // instead of dumping the raw markdown body. The author row
                // (above) and action bar / details panel (below) come from
                // PostCardView's shared chrome — mirrors Android's
                // FeedArticleItem. Extracted to a helper so the main `body`
                // builder stays under the Swift type-checker's complexity cap.
                articleBody(displayEvent)
            } else {
            VStack(alignment: .leading, spacing: 8) {
                // NIP-22 comment scoped to a web page (or other external
                // identifier). Sits above the comment text: the page is what's
                // being discussed, so it reads as the subject the remark
                // answers rather than a link trailing off the end of it.
                //
                // `externalParent`, not `externalRoot`: only a TOP-LEVEL
                // comment gets the card. Every reply in the thread carries the
                // same `I`/`K` root scope forward (NIP-22 requires it), so
                // keying off the root would repeat the source card on each
                // reply — the subject is already established by the comment
                // being replied to, and the "Replying to X" row above gives
                // the local context.
                if !isCovered, let external = Nip22.externalParent(of: displayEvent) {
                    externalContentCard(external)
                }

                if isCovered {
                    SensitiveCover(event: displayEvent)
                } else if !displayEvent.content.isEmpty || !displayEvent.tags.isEmpty {
                    let cap = Self.longPostCollapsedHeight
                    let pixelLong = naturalTextHeight > cap + Self.longPostMinOverflow
                    // Char-count path is independent of measured height: a
                    // 600+ char body wraps to ~12 lines (well under the
                    // 66%-screen cap), so the height check alone would let
                    // it escape truncation entirely. Measure the *text*
                    // length (excluding inline media URLs) — a short caption
                    // with several image URLs can exceed the raw threshold
                    // without being a long text post. The raw-count guard
                    // keeps the parse off the hot path for short posts.
                    let charLong = displayEvent.content.count > Self.longPostCharThreshold
                        && ContentParser.textualLength(content: displayEvent.content, tags: displayEvent.tags) > Self.longPostCharThreshold
                    let isLong = pixelLong || charLong
                    let collapsedHeight = pixelLong ? cap : Self.longPostTextCollapsedHeight
                    let collapsed = isLong && !contentExpanded
                    VStack(alignment: .leading, spacing: 6) {
                        // Text portion: leading inline groups only. Capped at
                        // `cap` when collapsed so a long body folds at the
                        // toggle line, not partway through trailing media.
                        RichContentView(
                            content: displayEvent.content,
                            tags: displayEvent.tags,
                            profiles: profiles,
                            authorPubkey: displayEvent.pubkey,
                            eventId: staysPrivate ? nil : displayEvent.id,
                            onProfileTap: onProfileTap,
                            onNoteTap: onNoteTap,
                            onHashtagTap: onHashtagTap,
                            onPlainTextTap: { onNoteTap?(displayEvent.id) },
                            linksEnabled: true,
                            // Each inline-text run publishes its height up
                            // `RichTextContentHeightKey` so "Show more" can
                            // trigger off text length alone.
                            reportsTextHeight: true,
                            renderMode: .textPortion
                        )
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(
                            maxHeight: collapsed ? collapsedHeight : .infinity,
                            alignment: .top
                        )
                        .clipped()
                        .onPreferenceChange(RichTextContentHeightKey.self) { h in
                            if h > naturalTextHeight + 0.5 {
                                naturalTextHeight = h
                            }
                        }
                        .contentShape(Rectangle())
                        .overlay(alignment: .bottom) {
                            if collapsed {
                                LinearGradient(
                                    colors: [Color.wispBackground.opacity(0), Color.wispBackground],
                                    startPoint: .top,
                                    endPoint: .bottom
                                )
                                .frame(height: 48)
                                .allowsHitTesting(false)
                            }
                        }

                        if isLong {
                            Button {
                                withAnimation(.easeInOut(duration: 0.2)) {
                                    contentExpanded.toggle()
                                }
                            } label: {
                                Text(contentExpanded ? "Show less" : "Show more")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(Color.zapInteractive)
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 7)
                                    .background(Color.wispSurfaceVariant.opacity(0.6), in: Capsule())
                                    .contentShape(Capsule())
                            }
                            .buttonStyle(.plain)
                            .frame(maxWidth: .infinity, alignment: .center)
                            .padding(.top, 4)
                        }

                        // Media portion: everything from the first
                        // block/media group onward. Always rendered, even
                        // when collapsed — peeked to `mediaPeekHeight` so
                        // the user can see media exists below the "Show
                        // more" toggle. Expands to natural size on toggle.
                        RichContentView(
                            content: displayEvent.content,
                            tags: displayEvent.tags,
                            profiles: profiles,
                            authorPubkey: displayEvent.pubkey,
                            eventId: staysPrivate ? nil : displayEvent.id,
                            onProfileTap: onProfileTap,
                            onNoteTap: onNoteTap,
                            onHashtagTap: onHashtagTap,
                            onPlainTextTap: { onNoteTap?(displayEvent.id) },
                            linksEnabled: true,
                            renderMode: .mediaPortion
                        )
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(
                            maxHeight: collapsed ? Self.mediaPeekHeight : .infinity,
                            alignment: .top
                        )
                        .clipped()
                        .contentShape(Rectangle())
                        .overlay(alignment: .bottom) {
                            if collapsed {
                                LinearGradient(
                                    colors: [Color.wispBackground.opacity(0), Color.wispBackground],
                                    startPoint: .top,
                                    endPoint: .bottom
                                )
                                .frame(height: 32)
                                .allowsHitTesting(false)
                            }
                        }
                    }
                }

                if !isCovered { translationInline(for: displayEvent) }

                if !isCovered, displayEvent.kind == Nip88.kindPoll || displayEvent.kind == Nip69.kindZapPoll {
                    PollSection(
                        pollEvent: displayEvent,
                        onCastVote: { optionIds in handleCastVote(displayEvent, optionIds: optionIds) },
                        onZapVote: { idx in
                            zapPollOptionIndex = idx
                            triggerZapOrWalletSetup()
                        },
                        // Zap votes are post-level zaps on the poll author —
                        // same recipient-address gate as the action-bar bolt.
                        zapVotingEnabled: ZapGate.postZapVisible(recipientLud16: displayProfile?.lud16)
                    )
                }

                let effectiveZappers = repoBox.counts.zappers.isEmpty ? (engagement?.zappers ?? []) : repoBox.counts.zappers
                if let topZapper = effectiveZappers.max(by: { $0.sats < $1.sats }) {
                    TopZapperPill(
                        zapper: topZapper,
                        profile: profiles[topZapper.pubkey] ?? ProfileRepository.shared.get(topZapper.pubkey),
                        profiles: profiles
                    ) {
                        onProfileTap?(topZapper.pubkey)
                    }
                }

                if !activeUserIsWatchOnly { actionBar }

                if expanded {
                    NoteDetailsPanel(
                        zappers: repoBox.counts.zappers.isEmpty ? (engagement?.zappers ?? []) : repoBox.counts.zappers,
                        reactors: repoBox.counts.reactors.isEmpty ? (engagement?.reactors ?? []) : repoBox.counts.reactors,
                        reposters: repoBox.counts.reposters.isEmpty ? (engagement?.reposters ?? []) : repoBox.counts.reposters,
                        quoters: repoBox.counts.quoters.isEmpty ? (engagement?.quoters ?? []) : repoBox.counts.quoters,
                        relays: combinedRelays(for: displayEvent.id),
                        tags: displayEvent.tags,
                        createdAt: displayEvent.createdAt,
                        kind: displayEvent.kind,
                        pollEvent: !isCovered && (displayEvent.kind == Nip88.kindPoll || displayEvent.kind == Nip69.kindZapPoll) ? displayEvent : nil,
                        profiles: profiles,
                        onProfileTap: onProfileTap,
                        onNoteTap: onNoteTap
                    )
                    // Lazy-fetch NIP-18 quoters on first expand. The feed /
                    // thread engagement subscriptions deliberately don't
                    // stream `#q` matches (too heavy for a row almost no one
                    // opens), so the "Quoted by" data is pulled here
                    // instead. The repo dedupes per id for the app's
                    // lifetime, so re-expanding is free.
                    .task(id: displayEvent.id) {
                        engagementRepo.fetchQuoters(
                            eventId: displayEvent.id,
                            authorPubkey: displayEvent.pubkey
                        )
                    }
                    // Pure fade — the prior `.move(edge: .top)` made the
                    // top-of-panel content (the reactor avatar row) settle
                    // into place before the rows below caught up, so the
                    // expansion read as two staggered animations instead of
                    // one card revealing.
                    .transition(.opacity)
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 14)
            .padding(.bottom, 12)
            }
        }
        .contentShape(Rectangle())
        .modifier(TapToExpand(enabled: expandOnTap && !ancestorCompact, expanded: $expanded))
        .onAppear {
            let displayed = resolveRepost().event
            #if DEBUG
            // Stall-diagnostics breadcrumb: record which row is on screen so a
            // MAIN STALL during this row's render names the offending note.
            let imeta = displayed.tags.reduce(0) { $0 + ($1.first == "imeta" ? 1 : 0) }
            let hasQuote = displayed.tags.contains { $0.first == "q" }
                || displayed.content.contains("nostr:nevent")
                || displayed.content.contains("nostr:note")
            let snippet = displayed.content.prefix(48).replacingOccurrences(of: "\n", with: " ")
            PerfTrace.enterRow(
                note: String(displayed.id.prefix(12)),
                media: "kind=\(displayed.kind) clen=\(displayed.content.count) imeta=\(imeta) quote=\(hasQuote) “\(snippet)”"
            )
            #endif
            if displayed.kind == Nip88.kindPoll || displayed.kind == Nip69.kindZapPoll {
                // Deferred: markVisible can seed an @Observable tally box this
                // card reads — avoid mutating observed state during the update.
                Task { @MainActor in PollTallyRepository.shared.markVisible(pollEvent: displayed) }
            }
            if displayed.kind == 30023 {
                // Seed the article cache from the in-hand event so tapping the
                // preview opens the full reader without a relay round-trip.
                ArticleCache.shared.store(displayed)
            }
        }
        // Tag-only NIP-18 repost: `content` is empty so the inline JSON path
        // in `resolveRepost()` can't recover the original note. Mirror
        // `QuotedNoteView`'s fetch ladder — in-memory cache → local
        // EventStore → relay fan-out (hint relays + defaults on attempt 0,
        // user's outbox + extra fallbacks on attempt 1). On hit we seed
        // both the static inner-event cache and `resolvedInnerFromStore`,
        // which re-renders the row with the real kind-1. On miss after the
        // silent retry we flip `innerFetchFailed` so the placeholder
        // switches from spinner to a tap-to-retry button.
        .task(id: InnerFetchTaskKey(eventId: event.id, attempt: innerFetchAttempt)) {
            await fetchInnerForRepost()
        }
        // Translation runs through this view-bound session — TranslationSession
        // can only be obtained via this modifier. `startTranslation` (menu tap)
        // or the auto-translate task below set `translationConfig`, which spins
        // up a session scoped to this card. Progress and results land in the
        // shared TranslationRepository keyed by the repost-resolved event id,
        // so completed state survives row recycling.
        .translationTask(translationConfig) { session in
            let target = resolveRepost().event
            // The action also re-runs when an already-translated card
            // re-appears with its config still set — only proceed when work
            // is actually pending, so a terminal state isn't clobbered back
            // into a spinner (and translated again from scratch).
            let status = translationRepo.state(for: target.id).status
            guard status == .identifyingLanguage
                || status == .downloadingModel
                || status == .translating else { return }
            do {
                translationRepo.markDownloadingModel(eventId: target.id)
                // Shows the system download-consent sheet when the language
                // pair's model isn't installed yet.
                try await session.prepareTranslation()
                translationRepo.markTranslating(eventId: target.id)
                let response = try await session.translate(target.content)
                translationRepo.finish(eventId: target.id, translatedText: response.targetText)
            } catch is CancellationError {
                // View-bound session torn down mid-flight (row recycled /
                // navigation). Reset so the card doesn't show a permanent
                // spinner with the menu item disabled; the user can re-tap.
                translationRepo.resetToIdle(eventId: target.id)
            } catch {
                // Mirror Android's `e.message ?: "Translation failed"`.
                translationRepo.fail(eventId: target.id, message: error.localizedDescription)
            }
        }
        // Auto-translate (mirrors Android wisp's LaunchedEffect in PostCard).
        // iOS deviation: only fires when the language model is already
        // installed — prepareTranslation() would pop the system download
        // sheet mid-scroll otherwise. A manual Translate tap is the consent
        // path that downloads the model.
        .task(id: displayEventId) {
            // Ancestor-compact rows have no overflow menu and no inline
            // translation render site — don't burn detection/translation
            // work on them.
            guard !ancestorCompact, settings.autoTranslate else { return }
            let target = resolveRepost().event
            guard !target.content.isEmpty,
                  translationRepo.state(for: target.id).status == .idle else { return }
            guard let source = translationRepo.beginTranslation(
                eventId: target.id,
                content: target.content
            ) else { return }
            switch await LanguageAvailability().status(from: source, to: translationRepo.targetLanguage) {
            case .installed:
                armTranslation(source: source)
            case .supported:
                // Model not downloaded — skip silently (terminal, so
                // re-appearing doesn't re-detect); the menu still offers
                // Translate as the manual consent/download path.
                translationRepo.markSkippedNotInstalled(eventId: target.id)
            case .unsupported:
                translationRepo.fail(eventId: target.id, message: "Unsupported source language")
            @unknown default:
                break
            }
        }
        .sheet(item: $activeSheet) { sheet in
            switch sheet {
            case .addToList:
                if let keypair = NostrKey.load() {
                    NavigationStack {
                        AddToNoteListSheet(keypair: keypair, event: resolveRepost().event)
                    }
                }
            case .quoteCompose:
                if let keypair = NostrKey.load() {
                    ComposeView(keypair: keypair, mode: .quote(resolveRepost().event))
                }
            case .replyCompose:
                if let keypair = NostrKey.load() {
                    let target = resolveRepost().event
                    ComposeView(keypair: keypair, mode: .reply(parent: target, root: replyRootStub(for: target)))
                }
            case .emojiLibrary:
                EmojiLibrarySheet(mode: .pickForReaction { picked in
                    activeSheet = nil
                    sendReaction(picked)
                })
            case .noteReview:
                if let keypair = NostrKey.load() {
                    let target = resolveRepost().event
                    NoteReviewSheet(
                        parent: target,
                        imageUrls: NoteReviewTrigger.eligibleImageUrls(noteContent: target.content),
                        keypair: keypair,
                        onViewReply: { reply in onNoteTap?(reply.id) }
                    )
                }
            }
        }
        .modifier(DeletingCover(event: resolveRepost().event))
        .confirmationDialog(
            "Delete this note?",
            isPresented: $showDeleteConfirm,
            titleVisibility: .visible
        ) {
            Button("Delete", role: .destructive) {
                deleteNote(resolveRepost().event)
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(staysPrivate
                 ? "Delete it on this phone only? The other person can still see it."
                 : "Publishes a NIP-09 deletion request. Relays may keep their copy.")
        }
        .confirmationDialog(
            muteCandidate.map { "Mute \($0.displayName)?" } ?? "Mute this user?",
            isPresented: $showMuteUserConfirm,
            titleVisibility: .visible
        ) {
            Button("Mute", role: .destructive) {
                if let candidate = muteCandidate {
                    MuteRepository.shared.blockUser(candidate.pubkey, context: candidate.context)
                }
                muteCandidate = nil
            }
            Button("Cancel", role: .cancel) { muteCandidate = nil }
        } message: {
            // Was a sentence describing feed and thread behavior specifically.
            // It had drifted — muting also clears them from notifications and
            // publishes to the NIP-51 mute list — and the detail wasn't worth
            // the reading on a dialog whose title already says what it does.
            Text("Their posts will be hidden.")
        }
        .walletSetupPrompt(isPresented: $showWalletSetupPrompt)
        .alert(item: $actionAlert) { alert in
            Alert(title: Text(alert.title), message: Text(alert.message), dismissButton: .default(Text("OK")))
        }
        // Hoist a zap failure into the existing single-alert binding. We clear
        // the store entry as soon as we read it so the alert doesn't re-fire
        // on subsequent renders of the same value.
        .onChange(of: zapStore.errors[displayEventId]) { _, message in
            guard let message else { return }
            actionAlert = ActionAlert(title: "Zap Failed", message: message)
            // Deferred: clearError mutates the same @Observable store this
            // onChange observes — mutating it inline publishes during the update.
            let id = displayEventId
            Task { @MainActor in zapStore.clearError(eventId: id) }
        }
    }

    // MARK: - Repost Banner

    /// "Reposted by …" header, ported from the Android app. Pulls the
    /// aggregated reposter list out of `EngagementBox.counts.reposters`
    /// (populated by `EngagementRepository`'s engagement subscription
    /// against the inner kind-1 id) and stacks up to 5 overlapping
    /// avatars with a count-aware label.
    @ViewBuilder
    private func replyingToRow(for displayEvent: NostrEvent) -> some View {
        // Web-scoped NIP-22 comments have no `e` reply target, so admit them
        // explicitly — their context comes from the `I` tag instead.
        let hasTarget = Nip10.replyTarget(of: displayEvent) != nil
            || Nip22.externalRoot(of: displayEvent) != nil
        let label = hasTarget ? (replyToLabelOverride ?? replyingToLabel(for: displayEvent)) : nil
        if !ancestorCompact, label != nil || onHideMuted != nil {
            HStack(spacing: 4) {
                if let label {
                    Image(systemName: "arrowshape.turn.up.left.fill")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                    Text(label)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(inRecipeThread ? nil : 1)
                }
                if let onHideMuted {
                    Spacer(minLength: 8)
                    Button("Hide", action: onHideMuted)
                        .font(.caption)
                        .foregroundStyle(Color.zapInteractive)
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("muted-reply-hide")
                }
            }
            .padding(.horizontal, 12)
            .padding(.top, 8)
            .padding(.bottom, 2)
        }
    }

    private func replyingToLabel(for displayEvent: NostrEvent) -> String? {
        // A top-level comment scoped to a web page carries no `p` tags to name,
        // so fall back to the source itself — otherwise the row renders blank
        // and the comment looks like it's replying to nobody. Scoped to
        // `externalParent` so a REPLY to a comment names the person it answers
        // (it has `p` tags to use) rather than the article.
        if let external = Nip22.externalParent(of: displayEvent) {
            return "Commenting on \(external.displayHost ?? externalKindLabel(external.kind))"
        }
        var seen = Set<String>()
        let unique = displayEvent.tags
            .filter { $0.count >= 2 && $0[0] == "p" && $0[1] != displayEvent.pubkey }
            .map { $0[1] }
            .filter { seen.insert($0).inserted }
        guard !unique.isEmpty else { return nil }
        let shown = unique.prefix(2).map { pk in
            profiles[pk]?.displayString
                ?? ProfileRepository.shared.get(pk)?.displayString
                ?? npubShort(pk)
        }
        let remainder = unique.count - shown.count
        if remainder > 0 {
            return "Replying to \(shown.joined(separator: ", ")) and \(remainder) other\(remainder == 1 ? "" : "s")"
        }
        return "Replying to \(shown.joined(separator: ", "))"
    }

    private var repostBanner: some View {
        // Seed the wrapper's pubkey so the row paints with at least one
        // avatar before the engagement query returns. The wrapper itself
        // is one of the reposters, so this isn't optimistic — it's just
        // making the local truth visible on first frame.
        let wrapperPubkey = event.pubkey
        let aggregated = repoBox.counts.reposters
        // Wrapper-first ordering so the avatar we always have a profile
        // for shows up leftmost. The aggregated list may not include
        // the wrapper yet on the first frame.
        var ordered: [String] = [wrapperPubkey]
        for pk in aggregated where pk != wrapperPubkey {
            ordered.append(pk)
        }
        let maxAvatars = 5
        let visible = Array(ordered.prefix(maxAvatars))
        let total = ordered.count
        let firstName: String? = profiles[wrapperPubkey]?.displayString
            ?? profile?.displayString
        let label: String = {
            if total <= 1 {
                return "\(firstName ?? "Someone") reposted"
            } else if let firstName {
                return "\(firstName) and \(total - 1) others reposted"
            } else {
                return "\(total) people reposted"
            }
        }()
        let avatarSize: CGFloat = 18
        let stackOffset: CGFloat = 12  // 6pt overlap between adjacent 18pt circles

        return HStack(spacing: 6) {
            Image(systemName: "arrow.2.squarepath")
                .font(.system(size: 12, weight: .semibold))
            ZStack(alignment: .leading) {
                ForEach(Array(visible.enumerated()), id: \.offset) { index, pk in
                    NavigationLink(value: ProfileRoute(pubkey: pk)) {
                        CachedAvatarView(url: profiles[pk]?.picture, size: avatarSize)
                            .overlay(
                                Circle().stroke(Color.wispBackground, lineWidth: 1.5)
                            )
                    }
                    .buttonStyle(.plain)
                    .quickFollowOnLongPress(pubkey: pk)
                    .offset(x: CGFloat(index) * stackOffset)
                }
            }
            // Reserve the stacked-row width: leftmost avatar at 0, each next
            // shifted by `stackOffset`, plus the trailing avatar's full size.
            .frame(
                width: visible.isEmpty
                    ? 0
                    : CGFloat(visible.count - 1) * stackOffset + avatarSize,
                height: avatarSize,
                alignment: .leading
            )
            Text(label)
                .font(.caption)
                .lineLimit(1)
        }
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity, alignment: .center)
        .padding(.top, 8)
        .padding(.horizontal, 16)
        .onAppear {
            // Defer one runloop tick: `seedReposter` mutates an @Observable
            // EngagementBox this card observes, so running it synchronously here
            // mutates observed state *during* the view-update commit — SwiftUI's
            // "Publishing changes from within view updates" warning, which forces
            // an extra render pass for every repost card as it scrolls into view.
            let id = displayEventId
            let pk = wrapperPubkey
            Task { @MainActor in engagementRepo.seedReposter(eventId: id, reposterPubkey: pk) }
        }
    }

    // MARK: - Avatar

    private func avatar(picture: String?) -> some View {
        CachedAvatarView(url: picture, size: 40)
    }

    // MARK: - Article body

    /// Long-form (kind-30023) content region: the rich preview card plus the
    /// shared top-zapper pill, action bar, and details panel. Split out of the
    /// main `body` builder to keep that expression under the type-checker cap.
    @ViewBuilder
    private func articleBody(_ displayEvent: NostrEvent) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            ArticleFeedPreview(event: displayEvent)

            let effectiveZappers = repoBox.counts.zappers.isEmpty ? (engagement?.zappers ?? []) : repoBox.counts.zappers
            if let topZapper = effectiveZappers.max(by: { $0.sats < $1.sats }) {
                TopZapperPill(
                    zapper: topZapper,
                    profile: profiles[topZapper.pubkey] ?? ProfileRepository.shared.get(topZapper.pubkey),
                    profiles: profiles
                ) {
                    onProfileTap?(topZapper.pubkey)
                }
            }

            if !activeUserIsWatchOnly { actionBar }

            if expanded {
                NoteDetailsPanel(
                    zappers: repoBox.counts.zappers.isEmpty ? (engagement?.zappers ?? []) : repoBox.counts.zappers,
                    reactors: repoBox.counts.reactors.isEmpty ? (engagement?.reactors ?? []) : repoBox.counts.reactors,
                    reposters: repoBox.counts.reposters.isEmpty ? (engagement?.reposters ?? []) : repoBox.counts.reposters,
                    quoters: repoBox.counts.quoters.isEmpty ? (engagement?.quoters ?? []) : repoBox.counts.quoters,
                    relays: combinedRelays(for: displayEvent.id),
                    tags: displayEvent.tags,
                    createdAt: displayEvent.createdAt,
                    kind: displayEvent.kind,
                    pollEvent: nil,
                    profiles: profiles,
                    onProfileTap: onProfileTap,
                    onNoteTap: onNoteTap
                )
                .task(id: displayEvent.id) {
                    engagementRepo.fetchQuoters(
                        eventId: displayEvent.id,
                        authorPubkey: displayEvent.pubkey
                    )
                }
                .transition(.opacity)
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 14)
        .padding(.bottom, 12)
    }

    // MARK: - Video body

    /// NIP-71 addressable video (kinds 34235/34236) content region: the video
    /// card plus the shared action bar and details panel. Split out of the
    /// main `body` builder like `articleBody`.
    @ViewBuilder
    private func videoBody(_ displayEvent: NostrEvent) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if VideoRoute(event: displayEvent) == nil, SensitivePosts.shared.isCovered(displayEvent) {
                // It has no page of its own, where Show would be.
                SensitiveCover(event: displayEvent)
            } else {
                VideoCardContent(
                    event: displayEvent,
                    profiles: profiles,
                    onProfileTap: onProfileTap
                )
            }

            if !activeUserIsWatchOnly { actionBar }

            if expanded {
                NoteDetailsPanel(
                    zappers: repoBox.counts.zappers.isEmpty ? (engagement?.zappers ?? []) : repoBox.counts.zappers,
                    reactors: repoBox.counts.reactors.isEmpty ? (engagement?.reactors ?? []) : repoBox.counts.reactors,
                    reposters: repoBox.counts.reposters.isEmpty ? (engagement?.reposters ?? []) : repoBox.counts.reposters,
                    quoters: repoBox.counts.quoters.isEmpty ? (engagement?.quoters ?? []) : repoBox.counts.quoters,
                    relays: combinedRelays(for: displayEvent.id),
                    tags: displayEvent.tags,
                    createdAt: displayEvent.createdAt,
                    kind: displayEvent.kind,
                    pollEvent: nil,
                    profiles: profiles,
                    onProfileTap: onProfileTap,
                    onNoteTap: onNoteTap
                )
                .task(id: displayEvent.id) {
                    engagementRepo.fetchQuoters(
                        eventId: displayEvent.id,
                        authorPubkey: displayEvent.pubkey
                    )
                }
                .transition(.opacity)
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 14)
        .padding(.bottom, 12)
    }

    // MARK: - External content (NIP-22)

    /// The web page (or other NIP-73 identifier) a kind-1111 comment is
    /// scoped to, rendered *above* the comment text so the subject reads
    /// before the remark answering it — matching Amethyst and Jumble.
    ///
    /// Web roots reuse `LinkPreviewView`, which already handles OpenGraph
    /// fetch, caching, and the no-metadata fallback. Identifiers with no
    /// openable URL (a bare podcast GUID, an ISBN) get a plain labelled row
    /// instead of a dead preview card.
    @ViewBuilder
    private func externalContentCard(_ ref: Nip22.ExternalRef) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 4) {
                Image(systemName: "link")
                    .font(.caption2)
                Text(ref.displayHost ?? externalKindLabel(ref.kind))
                    .font(.caption)
                    .lineLimit(1)
            }
            .foregroundStyle(.secondary)

            if let url = ref.openableURL {
                LinkPreviewView(url: url.absoluteString)
            } else {
                Text(ref.value)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .truncationMode(.middle)
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.wispSurfaceVariant.opacity(0.3),
                                in: RoundedRectangle(cornerRadius: 12))
            }
        }
        .padding(.horizontal, 16)
    }

    /// Human label for a NIP-73 identifier type, used when there's no host to
    /// show (`podcast:item:guid` → "Podcast episode").
    private func externalKindLabel(_ kind: String) -> String {
        switch kind {
        case "web": return "Web page"
        case "isbn": return "Book"
        case "geo": return "Location"
        case "doi": return "Paper"
        default:
            if kind.hasPrefix("podcast:") { return "Podcast" }
            return "External content"
        }
    }

    // MARK: - Action Bar

    private var actionBar: some View {
        HStack(spacing: 0) {
            // The highest count we know about across the three sources, so cold
            // opens get a count from the engagement network query instantly,
            // without waiting for every reply event to stream in.
            // `forcedReplyCount` (the in-thread visible count,
            // blocked-author-aware) wins as more local replies arrive.
            let networkCount = max(repoBox.counts.replies, max(repoBox.diskReplyCount, engagement?.replies ?? 0))
            let replyCount = max(forcedReplyCount ?? 0, networkCount)
            Button {
                let target = resolveRepost().event
                if let route = onOpenReplyCompose {
                    route(target, replyRootStub(for: target))
                } else if let composePresenter {
                    composePresenter.openReply(parent: target, root: replyRootStub(for: target))
                } else {
                    activeSheet = .replyCompose
                }
            } label: {
                actionItem(
                    icon: "bubble.right",
                    count: replyCount
                )
            }
            .buttonStyle(.plain)
            .actionRowName(ActionRowName.reply.spoken(replyCount))
            Spacer(minLength: 0)
            heartAction
            Spacer(minLength: 0)
            // Hide repost/quote on private rumors — both would re-publish the
            // rumor id as a public kind-6 / kind-1 with q-tag, leaking the
            // encrypted chain. Reply, react, zap, bookmark stay visible.
            if !staysPrivate {
                repostAction
                Spacer(minLength: 0)
            }
            // Post-level zap (tap, long-press quick zap). Hidden wholesale when
            // `FeatureFlags.zapsOnPosts` is off (§4.8 kill switch) or when the
            // author has no lightning address — every zap would fail at send
            // time (§ZapGate); the author's profile keeps its own zap button.
            if ZapGate.postZapVisible(recipientLud16: resolveRepost().profile?.lud16) {
                zapAction
                Spacer(minLength: 0)
            }
            let isBookmarked = !noteListRepo.listsContaining(noteId: resolveRepost().event.id).isEmpty
            Button {
                activeSheet = .addToList
            } label: {
                actionItem(
                    icon: isBookmarked ? "bookmark.fill" : "bookmark",
                    count: nil,
                    tint: isBookmarked ? Color.wispPrimary : nil
                )
            }
            .buttonStyle(.plain)
            .actionRowName(ActionRowName.addToList.spoken(), isOn: isBookmarked)
            Spacer(minLength: 0)
            // Adaptive Cheffy Note Review slot (web `NoteActionBar` ml-auto
            // analog; Android's issue-#150 sixth slot). Rendered only when
            // the row's MEASURED width clears `NoteReviewTrigger.inlineMinRowWidth`
            // — absent below it (a 375pt device stays menu-only), never
            // shrunk, never left to HStack squeeze semantics. The overflow
            // menu carries the same entry at every width.
            if noteReviewEligible && NoteReviewTrigger.meetsInlineWidth(actionRowWidth) {
                ActionRowButton(item: ActionRowItem(glyph: .custom(AnyView(CheffyIcon(size: ActionRowItem.glyphSize))))) {
                    openNoteReview()
                }
                .accessibilityLabel(NoteReview.entryTitle)
                .accessibilityIdentifier("note-review-inline")
                Spacer(minLength: 0)
            }
            // Expand / collapse goes through the same 44×44 control as every
            // other item in the row (§6: no per-icon overrides).
            ActionRowButton(item: ActionRowItem(glyph: .symbol(expanded ? "chevron.up" : "chevron.down"))) {
                withAnimation(.easeInOut(duration: 0.2)) { expanded.toggle() }
            }
            .accessibilityLabel((expanded ? ActionRowName.hideDetails : .showDetails).spoken())
            .accessibilityIdentifier("post-details-toggle")
        }
        .foregroundStyle(.secondary)
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.width
        } action: { width in
            actionRowWidth = width
        }
    }

    /// Zap button with the in-flight pulse + success burst overlay. While
    /// `ZapAnimationStore.shared.inFlight` contains this card's event id the
    /// label is replaced by a pulsing bolt and the sats label is hidden
    /// (matches Android `ActionBar.kt:221`). The 160-pt burst overlay is always
    /// mounted (`isActive` toggles the animation) so SwiftUI doesn't have to
    /// race view-creation against the 1.1 s burst window. `.zIndex(1)` lifts
    /// the burst above neighbouring action-bar items so the particles aren't
    /// clipped by sibling Buttons / their own overlays.
    private var zapAction: some View {
        let eventId = displayEventId
        let isFlying = zapStore.inFlight.contains(eventId)
        let isBursting = zapStore.bursting.contains(eventId)
        let isOwnPost = (myPubkey != nil) && (myPubkey == resolveRepost().event.pubkey)
        let isInteractive = !isFlying && !isOwnPost
        let zapSats = repoBox.counts.zapSats > 0 ? repoBox.counts.zapSats : (engagement?.zapSats ?? 0)
        return ZStack {
            if isFlying {
                ActionRowItem(glyph: .custom(AnyView(LightningPulseView(image: settings.zapImage))))
            } else {
                // Orange only when *we* zapped (mirrors iReposted / iReactedEmoji);
                // otherwise grey, even when others have zapped the note.
                // Always show a number; plain "0" (not a fiat "$0.00") when unzapped.
                ActionRowItem(
                    glyph: .image(settings.zapImage),
                    label: zapSats > 0 ? (zapLabel(zapSats) ?? "0") : "0",
                    tint: iZapped ? Color.wispZapColor : .secondary
                )
            }
        }
        .contentShape(Rectangle())
        // XCUI can only see (and the zap-gating screenshot test can only
        // assert on) elements, not bare gesture ZStacks.
        .accessibilityElement(children: .combine)
        .actionRowName(ActionRowName.zap.spoken(zapSats > 0 ? CurrencyFormatter.full(sats: zapSats) : nil), isOn: iZapped)
        .accessibilityAddTraits(isInteractive ? .isButton : [])
        .accessibilityIdentifier("post-zap-action")
        // Tap = open composer. Recorded behind the `zapLongPressFired`
        // guard so the same touch sequence that fires an instant zap
        // doesn't ALSO open the composer on finger-lift — SwiftUI fires
        // both gestures by default when they're applied as siblings.
        .onTapGesture {
            guard isInteractive else { return }
            if zapLongPressFired {
                zapLongPressFired = false
                return
            }
            Haptics.shared.blip()
            triggerZapOrWalletSetup()
        }
        // Long-press = instant zap (if opted-in + wallet set up). Using
        // `.onLongPressGesture(...onPressingChanged:)` instead of
        // `.simultaneousGesture(LongPressGesture)` because the modifier
        // form is the only public SwiftUI API that exposes a touch-down
        // callback — `onPressingChanged(true)` fires the instant the
        // finger lands, which is where the medium "I see your press"
        // haptic plays. The prior `DragGesture(minimumDistance: 0)`
        // simultaneous-gesture pattern was getting swallowed when
        // composed with the Button's internal tap recognizer, so the
        // touch-down haptic never fired at all. Dropping the Button
        // (this view is now a plain ZStack with explicit tap +
        // long-press gestures) avoids that arbitration entirely.
        //
        // 0.25 s recognition window is short enough that the press
        // doesn't feel stalled but still long enough to clearly
        // distinguish from a quick tap.
        .onLongPressGesture(
            minimumDuration: 0.25,
            maximumDistance: 50,
            perform: {
                guard isInteractive else { return }
                zapLongPressFired = true
                if settings.quickZapEnabled,
                   let store = walletStore, store.mode != nil,
                   let amount = resolvedInstantZapSats() {
                    // Sharp CoreHaptics tap at the moment of instant-zap
                    // commit. CoreHaptics is used (not the UIKit
                    // UIImpactFeedbackGenerator) because the device may
                    // have System Haptics disabled in Settings → Sounds
                    // & Haptics, which silences UIFeedbackGenerator but
                    // not CHHapticEngine. Mirrors the same engine path
                    // that the success-side `zapBuzz` already uses.
                    Haptics.shared.zapCommitThump()
                    fireQuickZap(amountSats: amount)
                } else {
                    // Composer fall-through: light recognised-tap
                    // feedback is enough because the sheet rising is
                    // its own unmistakable visual confirmation.
                    Haptics.shared.blip()
                    triggerZapOrWalletSetup()
                }
            },
            onPressingChanged: { _ in }
        )
        .overlay(alignment: .center) {
            ZapBurstView(isActive: isBursting)
                .frame(width: 160, height: 160)
                .allowsHitTesting(false)
        }
        .zIndex(1)
    }

    private var repostAction: some View {
        let count = resolvedRepostCount
        let tint: Color? = iReposted ? Color.wispRepostColor : nil
        return Button {
            showRepostMenu = true
        } label: {
            actionItem(icon: "arrow.2.squarepath", count: count, tint: tint)
        }
        .buttonStyle(.plain)
        .actionRowName(ActionRowName.repost.spoken(count), isOn: iReposted)
        .popover(isPresented: $showRepostMenu) {
            VStack(alignment: .leading, spacing: 0) {
                if iReposted {
                    popoverMenuItem(
                        title: "Undo Repost",
                        systemImage: "arrow.2.squarepath",
                        role: .destructive
                    ) {
                        showRepostMenu = false
                        undoRepost()
                    }
                    Divider()
                } else if !PantryPosts.shared.holds(displayEventId) {
                    popoverMenuItem(
                        title: "Repost",
                        systemImage: "arrow.2.squarepath"
                    ) {
                        showRepostMenu = false
                        sendRepost()
                    }
                    Divider()
                }
                popoverMenuItem(
                    title: "Quote",
                    systemImage: "quote.bubble"
                ) {
                    showRepostMenu = false
                    if let route = onOpenQuoteCompose {
                        route(resolveRepost().event)
                    } else if let composePresenter {
                        composePresenter.openQuote(resolveRepost().event)
                    } else {
                        activeSheet = .quoteCompose
                    }
                }
            }
            .frame(minWidth: 200)
            .presentationCompactAdaptation(.popover)
        }
    }

    /// Row inside a `.popover`-based action menu. Matches the visual
    /// rhythm of SwiftUI's `Menu` items (Label-style icon + title, full
    /// row tap target) but renders inside a regular Button so no system
    /// press animation runs on the parent action-bar icon.
    @ViewBuilder
    private func popoverMenuItem(
        title: String,
        systemImage: String,
        role: ButtonRole? = nil,
        disabled: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        popoverMenuItem(title: title, role: role, disabled: disabled, icon: { Image(systemName: systemImage) }, action: action)
    }

    /// Same row with an arbitrary trailing icon (the Cheffy brand mark).
    @ViewBuilder
    private func popoverMenuItem<Icon: View>(
        title: String,
        role: ButtonRole? = nil,
        disabled: Bool = false,
        @ViewBuilder icon: () -> Icon,
        action: @escaping () -> Void
    ) -> some View {
        Button(role: role, action: action) {
            HStack(spacing: 12) {
                Text(title)
                Spacer(minLength: 0)
                icon()
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .foregroundStyle(role == .destructive ? AnyShapeStyle(Color.red) : (disabled ? AnyShapeStyle(.secondary) : AnyShapeStyle(.primary)))
    }

    private var overflowMenu: some View {
        let target = resolveRepost().event
        let isMine = (myPubkey != nil) && (myPubkey == target.pubkey)
        // The link and the pin list are public, so a private reply has neither.
        let shareItem = staysPrivate ? nil : shareURI(for: target)
        let threadRoot = Nip10.rootId(of: target) ?? target.id
        let muteRepo = MuteRepository.shared
        let userMuted = muteRepo.isBlocked(target.pubkey)
        let threadMuted = muteRepo.isThreadMuted(threadRoot)

        return Button {
            showOverflowMenu = true
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 13))
                .rotationEffect(.degrees(90))
                .frame(width: 22, height: 22)
                .contentShape(Rectangle())
                .foregroundStyle(.secondary)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(ActionRowName.moreOptions.spoken())
        .accessibilityIdentifier("post-overflow-menu")
        .popover(isPresented: $showOverflowMenu) {
            VStack(alignment: .leading, spacing: 0) {
                popoverMenuItem(title: "Add to List", systemImage: "bookmark") {
                    showOverflowMenu = false
                    activeSheet = .addToList
                }
                Divider()

                // Cheffy Note Review — image-bearing notes only, always
                // present when eligible (the narrow-screen fallback for the
                // adaptive inline slot; web `PostActionsMenu` parity).
                if noteReviewEligible {
                    popoverMenuItem(title: NoteReview.entryTitle, icon: { CheffyIcon(size: 20) }) {
                        showOverflowMenu = false
                        openNoteReview()
                    }
                    .accessibilityIdentifier("note-review-menu")
                    Divider()
                }

                if isMine, !staysPrivate {
                    popoverMenuItem(title: "Pin to Profile", systemImage: "pin") {
                        showOverflowMenu = false
                        pinNote(target)
                    }
                    Divider()
                }

                if !isMine {
                    popoverMenuItem(
                        title: "Report",
                        systemImage: "flag"
                    ) {
                        showOverflowMenu = false
                        ReportPresenter.shared.present(.event(target))
                    }
                    .accessibilityIdentifier("report-post")
                    Divider()
                    popoverMenuItem(
                        title: userMuted ? "Unmute User" : "Mute User",
                        systemImage: "speaker.slash"
                    ) {
                        showOverflowMenu = false
                        if userMuted {
                            muteRepo.unblockUser(target.pubkey)
                        } else {
                            // Confirmation prompt before muting — a direct
                            // mute can collapse the thread the user is
                            // reading (per #69) and is hard to discover how
                            // to undo.
                            let displayed = profiles[target.pubkey]?.displayString
                                ?? profile?.displayString
                                ?? Nip19.shortNpub(hex: target.pubkey)
                            muteCandidate = MuteCandidate(
                                pubkey: target.pubkey,
                                displayName: displayed,
                                context: .event(id: target.id, kind: target.kind)
                            )
                            showMuteUserConfirm = true
                        }
                    }
                    Divider()
                    popoverMenuItem(
                        title: threadMuted ? "Unmute Thread" : "Mute Thread",
                        systemImage: "bell.slash"
                    ) {
                        showOverflowMenu = false
                        if threadMuted {
                            muteRepo.unmuteThread(threadRoot)
                        } else {
                            muteRepo.muteThread(threadRoot)
                        }
                    }
                    Divider()
                }

                // A bare `ShareLink` here never presented: the row's tap both
                // dismissed this popover and tried to present the share sheet,
                // and the dismissal tore down the presenter first. Dismiss the
                // popover, then present a `UIActivityViewController` on the VC
                // beneath it (next runloop tick so the dismissal has settled).
                // Omit Share entirely when neither nevent1 nor note1 encodes —
                // never hand the user a dead zap.cooking link.
                if let shareItem {
                    popoverMenuItem(title: "Share", systemImage: "square.and.arrow.up") {
                        showOverflowMenu = false
                        DispatchQueue.main.async {
                            ShareSheetPresenter.present(url: shareItem)
                        }
                    }
                    Divider()
                }

                popoverMenuItem(
                    title: "Copy Note Text",
                    systemImage: "doc.on.doc",
                    disabled: target.content.isEmpty
                ) {
                    showOverflowMenu = false
                    copyNoteText(target)
                }
                Divider()
                popoverMenuItem(title: "Copy Note ID", systemImage: "lanyardcard") {
                    showOverflowMenu = false
                    copyNoteId(target)
                }
                Divider()
                popoverMenuItem(title: "Copy Note JSON", systemImage: "curlybraces") {
                    showOverflowMenu = false
                    copyNoteJson(target)
                }
                Divider()
                popoverMenuItem(title: "Copy npub", systemImage: "person.text.rectangle") {
                    showOverflowMenu = false
                    copyNpub(target)
                }
                if !staysPrivate, !PantryPosts.shared.holds(target.id) {
                    Divider()
                    popoverMenuItem(title: "Broadcast", systemImage: "antenna.radiowaves.left.and.right") {
                        showOverflowMenu = false
                        broadcast(target)
                    }
                }

                if isMine {
                    Divider()
                    popoverMenuItem(
                        title: "Delete",
                        systemImage: "trash",
                        role: .destructive
                    ) {
                        showOverflowMenu = false
                        // A Bite goes with its copies, and isn't gone until a relay has said so.
                        if BitePage.isClip(target), let keypair = NostrKey.load(), BiteDelete.isOffered(target, to: keypair) {
                            BiteDelete.shared.open(target, seenOn: BiteTrail.shared.relays(of: target), by: keypair)
                        } else {
                            showDeleteConfirm = true
                        }
                    }
                }

                // Last row, matching Android wisp's PostCard menu order. The
                // label tracks the translation lifecycle: idle → "Translate",
                // done → a Show Original / Show Translation toggle, and a
                // disabled "Same Language" when the note already matches the
                // device language.
                let tState = translationRepo.state(for: target.id)
                let translating = tState.status == .identifyingLanguage
                    || tState.status == .downloadingModel
                    || tState.status == .translating
                Divider()
                popoverMenuItem(
                    title: {
                        switch tState.status {
                        case .done: return showTranslation ? "Show Original" : "Show Translation"
                        case .sameLanguage: return "Same Language"
                        default: return "Translate"
                        }
                    }(),
                    systemImage: "character.bubble",
                    disabled: translating || tState.status == .sameLanguage
                ) {
                    showOverflowMenu = false
                    if tState.status == .done {
                        showTranslation.toggle()
                    } else {
                        startTranslation(target)
                    }
                }
            }
            .frame(minWidth: 240)
            .presentationCompactAdaptation(.popover)
        }
    }

    /// Inline translation status / result block rendered directly below the
    /// note content. Ported from Android wisp's PostCard translation UI:
    /// spinner + status text while working, divider + "Translated from X" +
    /// the translated text (same rich-content renderer as the body) when
    /// done, red error text on failure.
    @ViewBuilder
    private func translationInline(for displayEvent: NostrEvent) -> some View {
        let s = translationRepo.state(for: displayEvent.id)
        switch s.status {
        case .identifyingLanguage, .downloadingModel, .translating:
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                    .tint(Color.wispPrimary)
                Text(s.status == .identifyingLanguage ? "Detecting language…"
                     : s.status == .downloadingModel ? "Downloading language model…"
                     : "Translating…")
                    .font(.system(size: 12))
                    .foregroundStyle(Color.wispOnSurfaceVariant)
            }
            .padding(.vertical, 4)
        case .done:
            if showTranslation {
                VStack(alignment: .leading, spacing: 4) {
                    Divider().overlay(Color.wispOutline.opacity(0.3))
                    Text("Translated from \(s.sourceLanguage)")
                        .font(.system(size: 12))
                        .foregroundStyle(Color.wispOnSurfaceVariant)
                    RichContentView(
                        content: s.translatedText,
                        // Strip imeta tags: the parser appends orphan imeta
                        // media not referenced in the content, which would
                        // duplicate the note's gallery below the translated
                        // text. Keep the rest (custom-emoji tags etc.).
                        tags: displayEvent.tags.filter { $0.first != "imeta" },
                        profiles: profiles,
                        authorPubkey: displayEvent.pubkey,
                        eventId: staysPrivate ? nil : displayEvent.id,
                        onProfileTap: onProfileTap,
                        onNoteTap: onNoteTap,
                        onHashtagTap: onHashtagTap,
                        onPlainTextTap: { onNoteTap?(displayEvent.id) },
                        linksEnabled: true
                    )
                }
                .padding(.top, 4)
            }
        case .error:
            Text(s.errorMessage)
                .font(.system(size: 12))
                .foregroundStyle(.red)
                .padding(.vertical, 4)
        case .idle, .sameLanguage, .skippedNotInstalled:
            EmptyView()
        }
    }

    /// Kick off detection + translation for the (repost-resolved) note.
    /// Mirrors Android wisp's FeedViewModel.translateEvent →
    /// TranslationRepository.translate. The repository performs detection
    /// and the same-language short-circuit; on a translatable note, setting
    /// `translationConfig` drives the `.translationTask` on the card root,
    /// which owns the actual session.
    private func startTranslation(_ target: NostrEvent) {
        guard let source = translationRepo.beginTranslation(
            eventId: target.id,
            content: target.content
        ) else { return }
        showTranslation = true
        armTranslation(source: source)
    }

    /// Set or re-arm the configuration driving `.translationTask`.
    /// `TranslationSession.Configuration` is Equatable with an internal
    /// version counter that only `invalidate()` bumps — a freshly
    /// constructed config with the same language pair compares EQUAL to the
    /// old value and would never re-run the task (a retry after an error
    /// would hang on the spinner forever). So re-triggers must mutate +
    /// invalidate the existing config instead of replacing it.
    private func armTranslation(source: Locale.Language) {
        if translationConfig != nil {
            translationConfig?.source = source
            translationConfig?.target = translationRepo.targetLanguage
            translationConfig?.invalidate()
        } else {
            translationConfig = TranslationSession.Configuration(
                source: source,
                target: translationRepo.targetLanguage
            )
        }
    }

    private var myRepostEventId: String? {
        guard let me = myPubkey else { return nil }
        return repoBox.counts.reposterEventIds[me]
    }

    private var heartAction: some View {
        let displayed = displayReactedEmoji
        let custom = displayReactedCustomEmoji
        return Button {
            // Always open the picker — existing reactions are highlighted in
            // it and tapping one removes it. Pick whichever side of the heart
            // has more usable vertical space, then size the picker to fit that
            // space so it scrolls internally instead of getting clipped by the
            // popover. Reserve small margins for the status bar above and the
            // home indicator / tab bar below. Frame is read live from the
            // tracker so the anchor is correct for the heart's current scroll
            // position.
            let frame = heartFrameTracker.frame
            let screenHeight = UIScreen.main.bounds.height
            let topReserve: CGFloat = 60
            let bottomReserve: CGFloat = 80
            let popoverChrome: CGFloat = 32
            let availableBelow = max(0, screenHeight - bottomReserve - frame.maxY - popoverChrome)
            let availableAbove = max(0, frame.minY - topReserve - popoverChrome)
            let preferBelow = availableBelow >= availableAbove
            reactionArrowEdge = preferBelow ? .top : .bottom
            let chosenSpace = preferBelow ? availableBelow : availableAbove
            reactionPickerMaxHeight = min(192, max(80, chosenSpace))
            showReactionPicker = true
        } label: {
            let countLabel: String? = resolvedReactionCount > 0 ? formatCount(resolvedReactionCount) : nil
            if let emoji = displayed {
                ActionRowItem(glyph: .text(emoji), label: countLabel)
            } else if let custom {
                ActionRowItem(
                    glyph: .custom(AnyView(
                        EmojiText(
                            ":\(custom.shortcode):",
                            emojiMap: [custom.shortcode: custom.url],
                            textStyle: .body,
                            lineLimit: 1
                        )
                    )),
                    label: countLabel
                )
            } else {
                actionItem(
                    icon: iReactedEmoji != nil ? "heart.fill" : "heart",
                    count: resolvedReactionCount,
                    tint: iReactedEmoji != nil ? .pink : nil
                )
            }
        }
        .buttonStyle(.plain)
        .actionRowName(ActionRowName.like.spoken(resolvedReactionCount), isOn: iReactedEmoji != nil)
        // Continuously track the heart's global frame in a reference-type
        // box so the popover anchor stays correct as the user scrolls. The
        // write goes to a class property, not `@State` — so it doesn't
        // trigger a card re-render and keeps scroll smooth even with many
        // visible cards.
        .background(
            GeometryReader { geo in
                Color.clear
                    .onAppear { heartFrameTracker.frame = geo.frame(in: .global) }
                    .onChange(of: geo.frame(in: .global)) { _, newFrame in
                        heartFrameTracker.frame = newFrame
                    }
            }
        )
        .popover(isPresented: $showReactionPicker, arrowEdge: reactionArrowEdge) {
            EmojiReactionPicker(
                reactedKeys: myReactedKeys,
                onSelect: { picked in
                    showReactionPicker = false
                    if myReactedKeys.contains(Self.normalizeReactionKey(picked.frequencyKey)) {
                        removeReaction(key: picked.frequencyKey)
                    } else {
                        sendReaction(picked)
                    }
                },
                onPlus: {
                    showReactionPicker = false
                    if let route = onOpenEmojiLibrary {
                        route { picked in sendReaction(picked) }
                    } else if let composePresenter {
                        composePresenter.openEmojiReaction { picked in sendReaction(picked) }
                    } else {
                        activeSheet = .emojiLibrary
                    }
                }
            )
            .presentationCompactAdaptation(.popover)
        }
    }

    private func sendReaction(_ picked: PickedEmoji) {
        guard let keypair = NostrKey.load() else { return }
        let target = resolveRepost().event
        NSLog("[Reaction] sendReaction picked=%@ targetId=%@", picked.frequencyKey, target.id.prefix(8) as CVarArg)
        Task {
            do {
                try await ReactionSender.shared.react(to: target, keypair: keypair, picked: picked)
                Haptics.shared.blip()
                NSLog("[Reaction] react succeeded")
            } catch ReactionSender.SendError.notDelivered {
                SuccessToast.shared.show(PrivateDelivery.reactionRemoved, icon: "exclamationmark.circle", duration: 4)
            } catch {
                NSLog("[Reaction] react failed: %@", String(describing: error))
            }
        }
    }

    /// The configured instant-zap amount, or nil when it is unset — which
    /// falls the caller back to the composer sheet.
    private func resolvedInstantZapSats() -> Int64? {
        settings.quickZapAmountSats > 0 ? settings.quickZapAmountSats : nil
    }

    /// Fire a one-tap zap of `amountSats` to the displayed post's author.
    /// Routed through `ZapAnimationStore` so the in-flight pulse + success
    /// burst run on the post card exactly as they do from the full composer.
    private func fireQuickZap(amountSats: Int64) {
        guard let keypair = NostrKey.load(), let store = walletStore else { return }
        let target = resolveRepost().event
        let targetProfile = resolveRepost().profile
        let pollOptionIdx = zapPollOptionIndex
        let extraTags: [[String]] = pollOptionIdx.map { [["poll_option", String($0)]] } ?? []
        ZapAnimationStore.shared.send(
            keypair: keypair,
            wallet: store,
            recipientPubkey: target.pubkey,
            recipientLud16: targetProfile?.lud16,
            eventId: target.id,
            amountSats: amountSats,
            message: settings.quickZapMessage.trimmingCharacters(in: .whitespacesAndNewlines),
            relayHints: [],
            extraTags: extraTags,
            isAnonymous: staysPrivate,
            isPrivate: staysPrivate,
            onSuccessSats: { sats in
                if target.kind == Nip69.kindZapPoll, let idx = pollOptionIdx {
                    PollTallyRepository.shared.applyOptimisticZapVote(
                        pollEvent: target,
                        optionIndex: idx,
                        voterPubkey: keypair.pubkey,
                        sats: sats,
                        ts: Int(Date().timeIntervalSince1970)
                    )
                }
            }
        )
    }

    private func sendRepost() {
        guard let keypair = NostrKey.load() else { return }
        let target = resolveRepost().event
        Task {
            do {
                try await RepostSender.shared.repost(target, keypair: keypair)
                SuccessToast.shared.show("Reposted", icon: "arrow.2.squarepath", accent: .wispRepostColor)
            } catch RepostSender.SendError.alreadyReposted, RepostSender.SendError.privatePost {
                // No-op: button is also disabled, or gone, in these states.
            } catch RepostSender.SendError.pantryPost {
                SuccessToast.shared.show(PantryPosts.stays, icon: "info.circle", duration: 4)
            } catch {
                actionAlert = ActionAlert(title: "Repost failed", message: String(describing: error))
            }
        }
    }

    /// Remove the user's reaction matching `key` (a picker key: a unicode char
    /// or `:shortcode:`). Matches on the normalized key so a ❤️ tap also clears
    /// a legacy NIP-25 `+` reaction.
    private func removeReaction(key: String) {
        guard let keypair = NostrKey.load(), let me = myPubkey else { return }
        let nk = Self.normalizeReactionKey(key)
        guard let reactor = myReactors.first(where: { Self.normalizeReactionKey($0.emoji) == nk }),
              let reactionEventId = reactor.reactionEventId else { return }
        ReactionSender.shared.clearSent(pubkey: me, targetEventId: displayEventId, frequencyKey: reactor.emoji)
        EngagementRepository.shared.undoReaction(eventId: displayEventId, pubkey: me, emoji: reactor.emoji)
        Haptics.shared.blip()
        Task {
            do {
                try await DeletionSender.shared.deleteById(reactionEventId, kind: Nip25.kindReaction, keypair: keypair)
            } catch {
                NSLog("[Reaction] undo failed: %@", String(describing: error))
            }
        }
    }

    private func undoRepost() {
        guard let keypair = NostrKey.load(),
              let me = myPubkey,
              let repostEventId = myRepostEventId else { return }
        RepostSender.shared.clearSent(pubkey: me, targetEventId: displayEventId)
        EngagementRepository.shared.undoRepost(eventId: displayEventId, reposterPubkey: me)
        Haptics.shared.blip()
        Task {
            do {
                try await DeletionSender.shared.deleteById(repostEventId, kind: 6, keypair: keypair)
            } catch {
                NSLog("[Repost] undo failed: %@", String(describing: error))
            }
        }
    }

    private func pinNote(_ target: NostrEvent) {
        guard let keypair = NostrKey.load() else { return }
        Task {
            do {
                _ = try await PinNoteSender.shared.setPinned(noteId: target.id, pinned: true, keypair: keypair)
                actionAlert = ActionAlert(title: "Pinned", message: "Added to your profile pins.")
            } catch {
                actionAlert = ActionAlert(title: "Pin failed", message: String(describing: error))
            }
        }
    }

    private func deleteNote(_ target: NostrEvent) {
        guard let keypair = NostrKey.load() else { return }
        let onThisPhone = staysPrivate
        Task {
            do {
                guard try await DeletionSender.shared.delete(target, keypair: keypair) else { return }
                // Not an alert: that belongs to this card, which has left its list by now.
                if onThisPhone {
                    SuccessToast.shared.show("Deleted on this phone only. The other person can still see it.", icon: "trash", duration: 4)
                    return
                }
                SuccessToast.shared.show("Delete request sent")
                AccessibilityNotification.Announcement("Delete request sent").post()
            } catch DeletionSender.SendError.unchecked {
                actionAlert = ActionAlert(title: "Delete failed", message: "This post couldn\u{2019}t be checked, so nothing was deleted.")
            } catch {
                actionAlert = ActionAlert(title: "Delete failed", message: String(describing: error))
            }
        }
    }

    private func broadcast(_ target: NostrEvent) {
        guard let me = myPubkey else { return }
        // `@MainActor in` pins the UI mutation to main. Without it, the
        // assignment runs on whatever actor `RelayPool.publish` suspended on,
        // which leaves the alert in an inconsistent presentation state — the
        // OK button needs two or three taps to dismiss because SwiftUI is
        // still reconciling the off-main update when the first tap lands.
        Task { @MainActor in
            let succeeded: [String]
            do {
                succeeded = try await PostBroadcaster.broadcast(target, from: me)
            } catch PostBroadcaster.SendError.pantryPost {
                SuccessToast.shared.show(PantryPosts.stays, icon: "info.circle", duration: 4)
                return
            } catch {
                return // private: the menu doesn't offer it
            }
            guard !succeeded.isEmpty else {
                // Yield one runloop tick so the overflow popover finishes its
                // dismiss animation before the alert is presented. Without the
                // hop the alert can mount on top of a still-dismissing popover
                // and the popover dismissal eats the first OK tap. Only the
                // alert needs this; the toast is an overlay, not a presentation.
                try? await Task.sleep(nanoseconds: 50_000_000)
                actionAlert = ActionAlert(
                    title: "Broadcast failed",
                    message: "No relays accepted the event."
                )
                return
            }
            // Success confirms through the same top pill the composer uses on
            // publish — a modal interrupted the user for a fire-and-forget
            // re-publish they don't need to act on. Failure keeps the alert:
            // that one does warrant a deliberate acknowledgement.
            SuccessToast.shared.show(
                "Broadcast to \(succeeded.count) relay\(succeeded.count == 1 ? "" : "s")",
                icon: "antenna.radiowaves.left.and.right"
            )
        }
    }

    private func copyNoteId(_ target: NostrEvent) {
        let relays = RelayHintResolver.publicHints(
            forEventId: target.id,
            authorPubkey: target.pubkey,
            limit: 2
        )
        guard let idBytes = Hex.decode(target.id) else { return }
        let authorBytes = Hex.decode(target.pubkey).map { Array($0) }
        guard let bech = Nip19.neventEncode(eventId32: Array(idBytes), relays: relays, author32: authorBytes) else { return }
        UIPasteboard.general.string = bech
        QuickFollowToast.shared.show("Copied")
    }

    private func copyNpub(_ target: NostrEvent) {
        guard let bytes = Hex.decode(target.pubkey),
              let bech = Nip19.npubEncode(pubkey: Array(bytes)) else { return }
        UIPasteboard.general.string = bech
        QuickFollowToast.shared.show("Copied")
    }

    private func copyNoteJson(_ target: NostrEvent) {
        UIPasteboard.general.string = target.toJSON()
        QuickFollowToast.shared.show("Copied")
    }

    private func copyNoteText(_ target: NostrEvent) {
        UIPasteboard.general.string = target.content
        QuickFollowToast.shared.show("Copied")
    }

    /// Resolve the thread root for a reply to `target`. If `target` is itself a reply,
    /// build a minimal stub event for its NIP-10 `root` so ComposeView can emit a proper
    /// `["e", root, relay, "root", author]` tag. If `target` is the root, return `target` directly.
    private func replyRootStub(for target: NostrEvent) -> NostrEvent? {
        guard let rootId = Nip10.rootId(of: target), rootId != target.id else {
            return target
        }
        return NostrEvent(
            id: rootId, pubkey: Nip10.rootAuthorPubkey(of: target) ?? "", kind: 1,
            createdAt: 0, tags: [], content: "", sig: ""
        )
    }

    /// Canonical zap.cooking note URL. Prefer `/{nevent1…}`; fall back to
    /// `/{note1…}`. Returns nil (suppress Share) if neither encodes — never
    /// emit a raw-hex path the web `[nip19]` catch-all will not render.
    private func shareURI(for target: NostrEvent) -> String? {
        let relays = RelayHintResolver.publicHints(
            forEventId: target.id,
            authorPubkey: target.pubkey,
            limit: 2
        )
        if let idBytes = Hex.decode(target.id),
           let authorBytes = Hex.decode(target.pubkey),
           let nevent = Nip19.neventEncode(eventId32: Array(idBytes), relays: relays, author32: Array(authorBytes)) {
            return "https://zap.cooking/\(nevent)"
        }
        if let idBytes = Hex.decode(target.id),
           let note = Nip19.noteEncode(eventId: Array(idBytes)) {
            return "https://zap.cooking/\(note)"
        }
        return nil
    }

    private func combinedRelays(for eventId: String) -> [String] {
        var seenHosts = Set<String>()
        var ordered: [String] = []
        let raw = (engagement?.seenRelays ?? []).union(sourceTracker.relays(for: eventId))
        for url in raw {
            let host = (URL(string: url)?.host ?? url).lowercased()
            if seenHosts.insert(host).inserted { ordered.append(url) }
        }
        return ordered.sorted { ($0.lowercased()) < ($1.lowercased()) }
    }

    /// SF Symbol action item — the shared 44×44 / 20pt `ActionRowItem` (§6).
    /// Symbols size via `.font` so each keeps its natural visual weight.
    private func actionItem(icon: String, count: Int? = nil, label: String? = nil, tint: Color? = nil) -> some View {
        let text: String? = {
            if let label, !label.isEmpty { return label }
            if let count { return formatCount(count) }
            return nil
        }()
        return ActionRowItem(glyph: .symbol(icon), label: text, tint: tint)
    }

    private func zapLabel(_ sats: Int64?) -> String? {
        guard let sats, sats > 0 else { return nil }
        return CurrencyFormatter.short(sats: sats)
    }

    private func formatCount(_ n: Int) -> String {
        switch n {
        case 1_000_000...: String(format: "%.1fM", Double(n) / 1_000_000)
        case 1_000...: String(format: "%.1fk", Double(n) / 1_000)
        default: "\(n)"
        }
    }

    // MARK: - Helpers

    private struct ResolvedPost {
        let event: NostrEvent
        let profile: ProfileData?
        let isRepost: Bool
    }

    /// Process-wide cache for the JSON-parsed inner event of kind-6 reposts.
    /// `resolveRepost()` is called many times per render (once in `body`, plus
    /// indirectly via every computed property that reads `displayEventId`,
    /// `myReactor`, `iReposted`, the action bar, the share menu, etc.). Re-
    /// parsing the event JSON on each call is a measurable scroll-frame cost
    /// in long threads. Event ids are immutable so caching is safe.
    private final class InnerEventBox {
        let event: NostrEvent
        init(_ event: NostrEvent) { self.event = event }
    }
    private static let innerEventCache: NSCache<NSString, InnerEventBox> = {
        let cache = NSCache<NSString, InnerEventBox>()
        cache.countLimit = 256
        return cache
    }()

    private func resolveRepost() -> ResolvedPost {
        guard event.kind == 6 else {
            return ResolvedPost(
                event: event,
                profile: profile ?? ProfileRepository.shared.get(event.pubkey),
                isRepost: false
            )
        }
        // Lists leave out a repost of something deleted or reported when they can tell from
        // the repost. Who wrote a fetched original is only known here.
        if let inner = heldInner, !Self.isWithheld(inner) {
            return ResolvedPost(
                event: inner,
                profile: profiles[inner.pubkey] ?? ProfileRepository.shared.get(inner.pubkey),
                isRepost: true
            )
        }
        // Kind-6 wrapper whose inner kind-1 we couldn't resolve yet (no usable
        // copy inside, async fetch hasn't returned), or whose author deleted
        // it. Mark as repost anyway so the wrapper's NIP-18 `e` tag doesn't
        // trip `Nip10.replyTarget` and render a misleading "Replying to" row
        // over a blank body.
        return ResolvedPost(
            event: event,
            profile: profile ?? ProfileRepository.shared.get(event.pubkey),
            isRepost: true
        )
    }

    /// The post inside this repost: the fetched original, or else the copy it holds. It can be one
    /// that isn't shown (`isWithheld`).
    private var heldInner: NostrEvent? {
        guard event.kind == 6 else { return nil }
        if let resolvedInnerFromStore { return resolvedInnerFromStore }
        if let box = Self.innerEventCache.object(forKey: event.id as NSString) { return box.event }
        return RepostedPost.copy(in: event)
    }

    /// Its author deleted it, or the member reported it.
    private static func isWithheld(_ post: NostrEvent) -> Bool {
        DeletionTracker.shared.isDeletedForEvent(eventId: post.id, author: post.pubkey)
            || ReportedContent.shared.isHidden(post)
    }

    /// Composite `.task` key so a retry (`innerFetchAttempt` bump) re-runs
    /// the fetch the same way an `event.id` change does. Same idea as
    /// `QuotedNoteView.TaskKey`.
    private struct InnerFetchTaskKey: Hashable {
        let eventId: String
        let attempt: Int
    }

    /// Relay hints scraped from the kind-6 wrapper's `e` and `p` tags
    /// (NIP-10 / NIP-18 third-element format: `["e", id, relayUrl]`). These
    /// are the relays the reposter saw the inner note on; trying them first
    /// is usually the fastest path to recover the original.
    private var innerRepostRelayHints: [String] {
        guard event.kind == 6 else { return [] }
        var hints: [String] = []
        var seen = Set<String>()
        for tag in event.tags where tag.count >= 3 && (tag[0] == "e" || tag[0] == "p") {
            let url = tag[2]
            guard !url.isEmpty, seen.insert(url).inserted else { continue }
            hints.append(url)
        }
        return hints
    }

    /// Drive the cache→store→relay ladder for kind-6 reposts without a usable copy.
    /// Bails early when the inner is already there (`heldInner`), also when
    /// it isn't shown, so the relay query is reserved for reposts
    /// that genuinely need a network round-trip.
    private func fetchInnerForRepost() async {
        guard event.kind == 6, heldInner == nil else { return }
        guard let innerId = FeedViewModel.innerRepostRef(of: event)?.id else { return }

        innerFetchFailed = false
        let hints = innerRepostRelayHints
        let result: NostrEvent? = innerFetchAttempt == 0
            ? await QuotedNoteCache.shared.fetch(eventId: innerId, relayHints: hints)
            : await QuotedNoteCache.shared.refetch(eventId: innerId, relayHints: hints, attempt: innerFetchAttempt)

        if let result = RepostedPost.original(result, id: innerId),
           !SafetyFilter.shared.isHardBlocked(event: result) {
            Self.innerEventCache.setObject(InnerEventBox(result), forKey: event.id as NSString)
            resolvedInnerFromStore = result
            return
        }
        // One silent retry with a broader relay set before giving up — the
        // same pattern QuotedNoteView uses for its inline embeds.
        if innerFetchAttempt == 0 {
            innerFetchAttempt = 1
        } else {
            innerFetchFailed = true
        }
    }

    /// Body replacement shown while the tag-only repost's inner kind-1 is
    /// either still in flight (spinner) or definitively missing after the
    /// broader retry (tap-to-retry button). A post its author deleted, or the
    /// member reported, is unavailable too, also when that happens while the
    /// card is open, and there is nothing to retry. Sits under the "Reposted by"
    /// banner; the reposter avatar/name/timestamp + action bar are all
    /// suppressed because they'd be redundant or operate on the wrong id.
    @ViewBuilder
    private var unresolvedRepostPlaceholder: some View {
        let isWithheld = heldInner.map { Self.isWithheld($0) } ?? false
        HStack(spacing: 10) {
            if isWithheld || innerFetchFailed {
                Image(systemName: "questionmark.circle")
                    .foregroundStyle(.tertiary)
                Text("Reposted note unavailable")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
                if !isWithheld {
                    Button {
                        innerFetchFailed = false
                        innerFetchAttempt += 1
                    } label: {
                        Text("Retry")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Color.zapInteractive)
                    }
                    .buttonStyle(.plain)
                }
            } else {
                ProgressView()
                    .tint(Color.zapInteractive)
                    .scaleEffect(0.8)
                Text("Loading reposted note…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
    }

    private func npubShort(_ pubkey: String) -> String {
        Nip19.shortNpub(hex: pubkey)
    }

    private func handleCastVote(_ pollEvent: NostrEvent, optionIds: [String]) {
        guard let keypair = NostrKey.load() else { return }
        Task { _ = await PollVoteSender.castVote(pollEvent: pollEvent, optionIds: optionIds, keypair: keypair) }
    }

    /// Open the zap composer if a wallet is configured. Otherwise surface a
    /// confirmation prompt that suggests setting one up — without it the
    /// zap button was a silent no-op (a `ZapSheet` presented without a
    /// configured wallet renders nothing, leaving the user wondering
    /// whether the tap registered).
    ///
    /// Routed to the app-root host through `ZapRoute`, never a local
    /// `.sheet`. The zap sheet raises the keyboard (deferred amountFocused
    /// in ZapSheet.onAppear); presenting it from this recyclable row caused
    /// the open/close loop — a diagnostic trace (2026-06-07) showed keyboard
    /// willShow → row recycled ~2ms later → sheet torn down → the surviving
    /// @State re-presents, cycling every ~0.5s. Same cure as
    /// reply/quote/emoji: host from the never-recycled root. The card used
    /// to keep a local `.zap` sheet as a fallback for a missing presenter;
    /// that fallback was the bug's shape and is gone — `ZapRoute` is the one
    /// route (`ZapRouteTests` covers it; the exempt local hosts are listed in
    /// `ZapRoute`'s doc comment).
    private func triggerZapOrWalletSetup() {
        let resolved = resolveRepost()
        let target = resolved.event
        let pollOptionIdx = zapPollOptionIndex
        let outcome = ZapRoute.open(
            ZapSheetRequest(
                recipientPubkey: target.pubkey,
                recipientLud16: resolved.profile?.lud16,
                recipientName: resolved.profile?.displayString,
                eventId: target.id,
                extraTags: pollOptionIdx.map { [["poll_option", String($0)]] } ?? [],
                forcePrivate: staysPrivate,
                onSuccess: { sats in
                    if target.kind == Nip69.kindZapPoll, let idx = pollOptionIdx,
                       let me = NostrKey.load() {
                        PollTallyRepository.shared.applyOptimisticZapVote(
                            pollEvent: target,
                            optionIndex: idx,
                            voterPubkey: me.pubkey,
                            sats: sats,
                            ts: Int(Date().timeIntervalSince1970)
                        )
                    }
                }
            ),
            store: walletStore,
            presenter: composePresenter
        )
        switch outcome {
        case .presentedFromRoot:
            // Consumed into the request above; clear so a later non-poll
            // zap on this card doesn't inherit a stale option index.
            zapPollOptionIndex = nil
        case .walletSetupNeeded:
            showWalletSetupPrompt = true
        case .noRootHost:
            // Hosted outside `MainView`'s root (no presenter): nothing to
            // present from, and no local fallback by design.
            break
        }
    }
}

// MARK: - Tap-to-Expand Modifier

private struct TapToExpand: ViewModifier {
    let enabled: Bool
    @Binding var expanded: Bool

    func body(content: Content) -> some View {
        if enabled {
            content.onTapGesture {
                withAnimation(.easeInOut(duration: 0.2)) { expanded.toggle() }
            }
        } else {
            content
        }
    }
}

// MARK: - Top Zapper Pill

/// The top zap on a post: avatar, bolt, amount, and the zap message when
/// there is one (e.g. "Gratitude from Zap Cooking"). Hierarchy
/// (ZapColors.swift): the bolt and the amount are the value tier and read
/// first; the message is supporting gray; the capsule is a subtle accent
/// hairline so the pill frames the amount without competing with it.
struct TopZapperPill: View {
    let zapper: Zapper
    let profile: ProfileData?
    /// Cached profiles for npub → name resolution inside the zap message —
    /// some clients embed "From: nostr:npub1…" as the message text, and the
    /// pill would otherwise render raw bech32.
    let profiles: [String: ProfileData]
    let onTap: () -> Void

    var body: some View {
        Button(action: onTap) {
            HStack(spacing: 6) {
                CachedAvatarView(url: profile?.picture, size: 18)
                HStack(spacing: 3) {
                    Image(systemName: "bolt.fill")
                        .font(.system(size: 11))
                    Text(CurrencyFormatter.short(sats: zapper.sats))
                        .font(.caption2.weight(.semibold))
                }
                .foregroundStyle(Color.wispZapColor)
                // The pill is one line, so an image comment shows as an
                // `[image]` marker rather than a truncated URL. The image
                // itself renders in the details panel's zap row.
                let message = Nip57.resolvingNpubUsernames(
                    in: ContentParser.compactImageMarkers(zapper.message),
                    profiles: profiles
                )
                if !message.isEmpty {
                    Text(message)
                        .font(.caption2)
                        .foregroundStyle(Color.textSecondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .overlay(
                Capsule().stroke(Color.zapSubtle, lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Note Details Panel

private struct NoteDetailsPanel: View {
    let zappers: [Zapper]
    let reactors: [Reactor]
    let reposters: [String]
    let quoters: [Quoter]
    let relays: [String]
    let tags: [[String]]
    let createdAt: Int
    /// The note's event kind, shown above "Seen on" — next to "Posted via …"
    /// it answers which kind was used by which client (e.g. a Ditto reply is
    /// KIND 1111 · COMMENT).
    let kind: Int
    /// Set when the note is a NIP-88 (1068) or NIP-69 (6969) poll. Drives the
    /// "Votes" section that groups voters under their chosen option.
    let pollEvent: NostrEvent?
    let profiles: [String: ProfileData]
    let onProfileTap: ((String) -> Void)?
    /// Tap on a quote-post avatar navigates to that quote's thread. Wired
    /// from `PostCardView.onNoteTap` — falls back to no-op when nil.
    let onNoteTap: ((String) -> Void)?

    @State private var relaysExpanded = false
    /// Option ids / zap-option keys whose voter list is currently expanded.
    @State private var expandedVoteOptions: Set<String> = []
    @State private var tallyRepo = PollTallyRepository.shared

    private static let relayChipLimit = 6
    /// Aligns an image comment with the zap row's text column (30pt avatar +
    /// 8pt spacing) instead of the panel edge.
    private static let zapCommentIndent: CGFloat = 38
    /// Keeps an image comment secondary to the zap row itself — the panel is a
    /// details list, not a media surface, so the image renders narrower than
    /// the full width a feed image gets. Tap opens it full screen. Bounding the
    /// width alone (rather than the height too) is deliberate: `InlineImageView`
    /// always claims the width it's offered, so a height bound would center a
    /// portrait image inside an over-wide slot and leave its rounded corners
    /// outside the drawn image.
    private static let zapImageMaxWidth: CGFloat = 240

    private var clientName: String? {
        guard let tag = tags.first(where: { $0.count >= 2 && $0[0] == "client" }) else { return nil }
        let value = tag[1].trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if pollEvent != nil {
                pollVotesSection
            }
            if !zappers.isEmpty {
                zapsSection
            }
            if !reposters.isEmpty {
                repostsSection
            }
            if !quoters.isEmpty {
                quotesSection
            }
            if !reactors.isEmpty {
                reactionsSection
            }
            kindSection
            if !relays.isEmpty {
                seenOnSection
            }
            postedAtSection
            if let name = clientName {
                postedViaSection(name: name)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(Color.secondary.opacity(0.08))
        )
        .onAppear {
            // Engagement actor pubkeys aren't part of kind-1 events, so
            // MissingProfileWatcher never sees them during feed load.
            // Submit them here so their profiles are fetched and broadcast
            // back into FeedViewModel's profiles dict for the avatar rows.
            var actors = Set(zappers.map(\.pubkey) + reposters + reactors.map(\.pubkey) + quoters.map(\.pubkey))
            if let pollEvent {
                let breakdown = PollTallyRepository.shared.voteBreakdown(for: pollEvent.id)
                actors.formUnion(breakdown.votersByOption.values.flatMap { $0 })
                actors.formUnion(breakdown.zappersByOption.values.flatMap { $0.map(\.pubkey) })
            }
            let unknown = actors.filter { profiles[$0] == nil }
            if !unknown.isEmpty {
                MissingProfileWatcher.shared.observePubkeys(unknown)
            }
        }
    }

    // MARK: - Poll votes (grouped by choice)

    /// Renders each poll choice as an expandable tab. Collapsed, a tab shows the
    /// option label and its tally; expanded, it lists the voters who picked it.
    /// Choices are ordered by tally (votes, or sats for zap polls) descending so
    /// the leading option leads.
    /// Whether the viewer may see the split at all. Same rule the poll body
    /// uses: without it the drawer handed the tally to anyone who tapped the
    /// chevron — including a reader the body was deliberately withholding it
    /// from — which made that gate decorative.
    private func mayRevealVotes(_ pollEvent: NostrEvent) -> Bool {
        if pollEvent.pubkey == NostrKey.load()?.pubkey { return true }
        let tally = PollTallyRepository.shared.tally(for: pollEvent.id)
        if pollEvent.kind == Nip69.kindZapPoll {
            return tally.userOptionIndex != nil || Nip69.isZapPollClosed(pollEvent)
        }
        return !tally.userVotes.isEmpty || Nip88.isPollEnded(pollEvent)
    }

    @ViewBuilder
    private var pollVotesSection: some View {
        if let pollEvent, mayRevealVotes(pollEvent) {
            // Touch `version` so live vote ingestion re-renders the section.
            let _ = tallyRepo.version
            let isZap = pollEvent.kind == Nip69.kindZapPoll
            let tally = PollTallyRepository.shared.tally(for: pollEvent.id)
            let breakdown = PollTallyRepository.shared.voteBreakdown(for: pollEvent.id)

            VStack(alignment: .leading, spacing: 6) {
                Text("Votes")
                    .font(.caption2)
                    .foregroundStyle(.secondary)

                if isZap {
                    let options = Nip69.parseZapPollOptions(pollEvent)
                        .sorted { (tally.satsCounts[$0.index] ?? 0) > (tally.satsCounts[$1.index] ?? 0) }
                    ForEach(options, id: \.index) { option in
                        let zappers = breakdown.zappersByOption[option.index] ?? []
                        voteTab(
                            key: "z\(option.index)",
                            label: option.label,
                            detail: "\(tally.satsCounts[option.index] ?? 0) sats · \(zappers.count)",
                            voterCount: zappers.count,
                            tint: Color.wispZapColor
                        ) {
                            ForEach(Array(zappers.enumerated()), id: \.offset) { _, z in
                                voterRow(pubkey: z.pubkey, trailing: "\(z.sats) sats", tint: Color.wispZapColor)
                            }
                        }
                    }
                } else {
                    let options = Nip88.parsePollOptions(pollEvent)
                        .sorted { (tally.voteCounts[$0.id] ?? 0) > (tally.voteCounts[$1.id] ?? 0) }
                    ForEach(options, id: \.id) { option in
                        let voters = breakdown.votersByOption[option.id] ?? []
                        let count = tally.voteCounts[option.id] ?? 0
                        voteTab(
                            key: option.id,
                            label: option.label,
                            detail: voteDetail(count: count, total: tally.totalVotes),
                            voterCount: voters.count,
                            tint: Color.wispPrimary
                        ) {
                            ForEach(Array(voters.enumerated()), id: \.offset) { _, pk in
                                voterRow(pubkey: pk, trailing: nil, tint: Color.wispPrimary)
                            }
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func voteTab<Content: View>(
        key: String,
        label: String,
        detail: String,
        voterCount: Int,
        tint: Color,
        @ViewBuilder content: @escaping () -> Content
    ) -> some View {
        let header = HStack(spacing: 8) {
            Text(label)
                .font(.caption.weight(.medium))
                .foregroundStyle(.primary)
                .lineLimit(1)
            Spacer(minLength: 4)
            Text(detail)
                .font(.caption.monospacedDigit())
                .foregroundStyle(.primary)
        }

        if voterCount == 0 {
            // No voters to reveal — render a flat, non-expandable row.
            header
                .padding(.vertical, 2)
        } else {
            DisclosureGroup(isExpanded: voteOptionBinding(key)) {
                VStack(alignment: .leading, spacing: 4) {
                    content()
                }
                .padding(.top, 4)
            } label: {
                header
            }
            .tint(.secondary)
        }
    }

    private func voteOptionBinding(_ key: String) -> Binding<Bool> {
        Binding(
            get: { expandedVoteOptions.contains(key) },
            set: { expand in
                if expand { expandedVoteOptions.insert(key) } else { expandedVoteOptions.remove(key) }
            }
        )
    }

    @ViewBuilder
    private func voterRow(pubkey: String, trailing: String?, tint: Color) -> some View {
        let profile = profiles[pubkey] ?? ProfileRepository.shared.get(pubkey)
        Button {
            onProfileTap?(pubkey)
        } label: {
            HStack(spacing: 8) {
                CachedAvatarView(url: profile?.picture, size: 24)
                Text(profile?.displayString ?? short(pubkey))
                    .font(.caption)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Spacer(minLength: 0)
                if let trailing {
                    Text(trailing)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(tint)
                }
            }
        }
        .buttonStyle(.plain)
        .padding(.leading, 8)
    }

    private func voteDetail(count: Int, total: Int) -> String {
        guard total > 0 else { return "\(count)" }
        let pct = Int((Double(count) / Double(total) * 100).rounded())
        return "\(count) · \(pct)%"
    }

    /// Multiple zaps from the same pubkey collapse into one row showing the
    /// combined sat total. Same shape as the notifications-side same-actor
    /// collapse — without this, a sender spamming N small zaps takes up N
    /// rows in the drawer and pushes legitimate zappers off the screen.
    private struct ZapperGroup: Identifiable {
        let pubkey: String
        let totalSats: Int64
        let count: Int
        /// First non-empty message from any zap in the group, used as the
        /// row label when present. We deliberately don't try to merge
        /// distinct messages — picking one keeps the row compact, and the
        /// `(×N)` suffix signals that more exist.
        let primaryMessage: String
        var id: String { pubkey }
    }

    private var groupedZappers: [ZapperGroup] {
        var order: [String] = []
        var totals: [String: Int64] = [:]
        var counts: [String: Int] = [:]
        var messages: [String: String] = [:]
        for z in zappers {
            if totals[z.pubkey] == nil {
                order.append(z.pubkey)
            }
            totals[z.pubkey, default: 0].addSats(z.sats)
            counts[z.pubkey, default: 0] += 1
            if messages[z.pubkey]?.isEmpty != false, !z.message.isEmpty {
                messages[z.pubkey] = z.message
            }
        }
        return order
            .map {
                ZapperGroup(
                    pubkey: $0,
                    totalSats: totals[$0] ?? 0,
                    count: counts[$0] ?? 0,
                    primaryMessage: messages[$0] ?? ""
                )
            }
            .sorted { $0.totalSats > $1.totalSats }
    }

    private var zapsSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(groupedZappers) { group in
                let zapProfile = profiles[group.pubkey] ?? ProfileRepository.shared.get(group.pubkey)
                // Image URLs in the comment render as images below the row, so
                // the label carries only what's left of the text. A comment
                // that was nothing but an image falls back to the sender's
                // name, which is what the row would show for a bare zap.
                let comment = ContentParser.splitImages(from: group.primaryMessage)
                VStack(alignment: .leading, spacing: 6) {
                    Button {
                        onProfileTap?(group.pubkey)
                    } label: {
                        HStack(spacing: 8) {
                            CachedAvatarView(url: zapProfile?.picture, size: 30)
                            VStack(alignment: .leading, spacing: 1) {
                                let baseLabel = comment.text.isEmpty
                                    ? (zapProfile?.displayString ?? short(group.pubkey))
                                    : Nip57.resolvingNpubUsernames(in: comment.text, profiles: profiles)
                                let label = group.count > 1
                                    ? "\(baseLabel) (×\(group.count))"
                                    : baseLabel
                                Text(label)
                                    .font(.caption)
                                    .foregroundStyle(.primary)
                                    .lineLimit(2)
                            }
                            Spacer(minLength: 0)
                            HStack(spacing: 3) {
                                Image(systemName: "bolt.fill")
                                    .font(.system(size: 11))
                                Text(CurrencyFormatter.short(sats: group.totalSats))
                                    .font(.caption.weight(.semibold))
                            }
                            .foregroundStyle(Color.wispZapColor)
                        }
                    }
                    .buttonStyle(.plain)

                    // Outside the profile Button so the image keeps its own
                    // tap (full screen) and long-press (copy / save) gestures.
                    if !comment.images.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(comment.images, id: \.url) { meta in
                                InlineImageView(meta: meta)
                                    .frame(maxWidth: Self.zapImageMaxWidth)
                            }
                        }
                        .padding(.leading, Self.zapCommentIndent)
                    }
                }
            }
        }
    }

    private var repostsSection: some View {
        HStack(alignment: .center, spacing: 8) {
            Image(systemName: "arrow.2.squarepath")
                .font(.system(size: 14))
                .foregroundStyle(Color.wispRepostColor)
                .frame(width: 22)
            StackedAvatarRow(
                pubkeys: reposters,
                profiles: profiles,
                onProfileTap: onProfileTap
            )
            Spacer(minLength: 0)
        }
        .padding(.vertical, 3)
    }

    /// "Quoted by" — NIP-18 quote reposts of this note. Stacked avatars are the
    /// quote-post authors; tapping a row navigates to the quote post itself
    /// (via `onNoteTap`), not the author's profile, because a "find what people
    /// said about this" affordance is the whole point of the section.
    private var quotesSection: some View {
        let unique = Array(NSOrderedSet(array: quoters.sorted { $0.createdAt > $1.createdAt })) as? [Quoter] ?? quoters
        return HStack(alignment: .center, spacing: 8) {
            Image(systemName: "quote.bubble")
                .font(.system(size: 17))
                .foregroundStyle(Color.wispPrimary)
                .frame(width: 22)
            StackedAvatarRow(
                pubkeys: unique.map(\.pubkey),
                profiles: profiles,
                onProfileTap: { pubkey in
                    guard let quote = unique.first(where: { $0.pubkey == pubkey }) else { return }
                    onNoteTap?(quote.eventId)
                }
            )
            Spacer(minLength: 0)
        }
        .padding(.vertical, 3)
    }

    private var reactionsSection: some View {
        let grouped = Dictionary(grouping: reactors, by: { $0.emoji })
        // Stable order: count desc, then emoji string asc as a tiebreaker.
        // `Dictionary.keys` iteration is non-deterministic between renders, so
        // ties were reshuffling every time the panel re-evaluated — visible as
        // emoji icons rapidly swapping while avatars streamed in.
        let sortedKeys = grouped.keys.sorted { lhs, rhs in
            let lc = grouped[lhs]?.count ?? 0
            let rc = grouped[rhs]?.count ?? 0
            if lc != rc { return lc > rc }
            return lhs < rhs
        }
        // Build a per-reaction emoji map so each row resolves its own shortcode against the
        // URL the reactor included in their kind-7 NIP-30 `emoji` tag. Falls back to the
        // local user's emoji set for shortcodes the reactor didn't tag (rare).
        let localMap = EmojiRepository.shared.resolvedCustomMap
        return VStack(alignment: .leading, spacing: 6) {
            ForEach(sortedKeys, id: \.self) { emoji in
                let group = grouped[emoji] ?? []
                let reactionMap = perReactionEmojiMap(for: group, fallback: localMap)
                HStack(alignment: .center, spacing: 8) {
                    EmojiText(
                        displayEmoji(emoji),
                        emojiMap: reactionMap,
                        textStyle: .body,
                        lineLimit: 1
                    )
                    .frame(width: 22)
                    StackedAvatarRow(
                        pubkeys: group.map(\.pubkey),
                        profiles: profiles,
                        onProfileTap: onProfileTap
                    )
                    Spacer(minLength: 0)
                }
            }
        }
    }

    private func perReactionEmojiMap(for group: [Reactor], fallback: [String: String]) -> [String: String] {
        var map = fallback
        for reactor in group {
            guard let url = reactor.customEmojiUrl,
                  reactor.emoji.hasPrefix(":"), reactor.emoji.hasSuffix(":"), reactor.emoji.count > 2
            else { continue }
            let shortcode = String(reactor.emoji.dropFirst().dropLast())
            map[shortcode] = url
        }
        return map
    }

    /// The event kind, styled like the other drawer rows so it sits beside
    /// "Posted via …" as the who-made-this pair: kind from `EventKindLabel`,
    /// client from the `client` tag.
    private var kindSection: some View {
        Text(EventKindLabel.label(for: kind))
            .font(.caption2)
            .foregroundStyle(.secondary)
    }

    private var seenOnSection: some View {
        let hosts = relays.map { hostname(of: $0) }
        let limit = Self.relayChipLimit
        let visible = (relaysExpanded || hosts.count <= limit) ? hosts : Array(hosts.prefix(limit))
        let hidden = max(0, hosts.count - visible.count)
        return VStack(alignment: .leading, spacing: 4) {
            Text("Seen on")
                .font(.caption2)
                .foregroundStyle(.secondary)
            FlowingChips(items: visible)
            if hidden > 0 || (relaysExpanded && hosts.count > limit) {
                Button {
                    withAnimation(.easeInOut(duration: 0.15)) { relaysExpanded.toggle() }
                } label: {
                    Text(relaysExpanded ? "Show less" : "+\(hidden) more")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(Color.zapInteractive)
                }
                .buttonStyle(.plain)
                .padding(.top, 2)
            }
        }
    }

    private func postedViaSection(name: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "app.badge")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            Text("Posted via \(name)")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
    }

    private var postedAtSection: some View {
        HStack(spacing: 6) {
            Image(systemName: "clock")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            Text(absoluteTimestamp(createdAt))
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
    }

    private func displayEmoji(_ raw: String) -> String {
        switch raw {
        case "+", "": return "❤️"
        case "-": return "👎"
        default: return raw
        }
    }

    private func short(_ pubkey: String) -> String {
        Nip19.shortNpub(hex: pubkey)
    }

    private func hostname(of relay: String) -> String {
        URL(string: relay)?.host ?? relay
    }
}

// MARK: - Stacked Avatars

private struct StackedAvatarRow: View {
    let pubkeys: [String]
    let profiles: [String: ProfileData]
    let onProfileTap: ((String) -> Void)?
    var max: Int = 5
    var size: CGFloat = 24
    var overlap: CGFloat = 10

    var body: some View {
        let visible = Array(pubkeys.prefix(max))
        let extra = pubkeys.count - visible.count
        HStack(spacing: -overlap) {
            ForEach(Array(visible.enumerated()), id: \.offset) { _, pk in
                let picture = profiles[pk]?.picture ?? ProfileRepository.shared.get(pk)?.picture
                Button {
                    onProfileTap?(pk)
                } label: {
                    CachedAvatarView(url: picture, size: size)
                        .overlay(
                            Circle().stroke(Color.wispBackground, lineWidth: 2)
                        )
                }
                .buttonStyle(.plain)
            }
            if extra > 0 {
                Text("+\(extra)")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .padding(.leading, overlap + 4)
            }
        }
    }
}

/// Reference-type frame box used by `PostCardView` to read the heart
/// button's current global frame at tap time without re-rendering the card
/// on every scroll-frame layout pass. Writes to `frame` from the
/// GeometryReader background are pure property mutations on a class
/// instance — SwiftUI's `@State` tracks the reference identity, not the
/// stored property, so re-renders don't fire.
private final class HeartFrameTracker {
    var frame: CGRect = .zero
}

// MARK: - Simple wrapping row of small text chips (for relay hostnames)

private struct FlowingChips: View {
    let items: [String]

    var body: some View {
        ChipFlowLayout(spacing: 6, lineSpacing: 6) {
            ForEach(items, id: \.self) { item in
                Text(item)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(
                        Capsule().fill(Color.secondary.opacity(0.15))
                    )
                    .lineLimit(1)
            }
        }
    }
}

private struct ChipFlowLayout: Layout {
    var spacing: CGFloat = 6
    var lineSpacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var totalHeight: CGFloat = 0
        var lineWidth: CGFloat = 0
        var lineHeight: CGFloat = 0

        // Mirror `placeSubviews` exactly: `lineWidth` always carries the trailing spacing
        // after each chip, so the wrap check `lineWidth + size > maxWidth` matches the
        // placement-time check `x + size > maxX`. Earlier this used a different formula
        // here vs. in placement, so the reported height was one row short and any
        // following sibling (e.g. the "Show less" button) overlapped the last chip.
        for view in subviews {
            let size = view.sizeThatFits(.unspecified)
            if lineWidth + size.width > maxWidth, lineWidth > 0 {
                totalHeight += lineHeight + lineSpacing
                lineWidth = 0
                lineHeight = 0
            }
            lineWidth += size.width + spacing
            lineHeight = max(lineHeight, size.height)
        }
        totalHeight += lineHeight
        return CGSize(width: maxWidth.isFinite ? maxWidth : lineWidth, height: totalHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x: CGFloat = bounds.minX
        var y: CGFloat = bounds.minY
        var lineHeight: CGFloat = 0

        for view in subviews {
            let size = view.sizeThatFits(.unspecified)
            if x + size.width > bounds.maxX, x > bounds.minX {
                x = bounds.minX
                y += lineHeight + lineSpacing
                lineHeight = 0
            }
            view.place(at: CGPoint(x: x, y: y), anchor: .topLeading, proposal: ProposedViewSize(size))
            x += size.width + spacing
            lineHeight = max(lineHeight, size.height)
        }
    }
}

// Module-level, lazily-created once. `DateFormatter()` construction is
// expensive and these were being rebuilt on every call — i.e. per row, per
// body evaluation, during scroll. Reused here; both functions are MainActor-
// isolated (default isolation) so no cross-thread access to the formatters.
private let postCardMonthDayFormatter: DateFormatter = {
    let f = DateFormatter()
    f.dateFormat = "MMM d"
    return f
}()
private let postCardAbsoluteDateFormatter: DateFormatter = {
    let f = DateFormatter()
    f.dateFormat = "MMM d, yyyy"
    return f
}()
private let postCardAbsoluteTimeFormatter: DateFormatter = {
    let f = DateFormatter()
    f.timeStyle = .short
    return f
}()

/// Twitter-style "Mar 5, 2026 · 8:52 PM" — used by ThreadView's focal post.
func absoluteTimestamp(_ timestamp: Int) -> String {
    let date = Date(timeIntervalSince1970: Double(timestamp))
    return "\(postCardAbsoluteDateFormatter.string(from: date)) · \(postCardAbsoluteTimeFormatter.string(from: date))"
}

func relativeTime(from timestamp: Int) -> String {
    let now = Date()
    let date = Date(timeIntervalSince1970: Double(timestamp))
    let seconds = Int(now.timeIntervalSince1970) - timestamp
    if seconds < 60 { return "now" }
    if seconds < 3600 { return "\(seconds / 60)m" }
    if seconds < 86400 { return "\(seconds / 3600)h" }
    if seconds < 604_800 { return "\(seconds / 86400)d" }
    // Years elapsed, counted on the calendar and truncated — a Jan 2023 note
    // read "4y" in mid-2026 because the old math divided by a fixed 365 days
    // and *rounded*, so anything past 3.5y jumped a year early. Every other
    // unit here truncates (59 minutes is "59m", never "1h"); this now matches,
    // and Calendar handles leap years so the boundary lands on the anniversary.
    if let years = Calendar.current.dateComponents([.year], from: date, to: now).year, years >= 1 {
        return "\(years)y"
    }
    return postCardMonthDayFormatter.string(from: date)
}



extension PostCardView: Equatable {
    /// Lets `.equatable()` skip re-rendering a feed row whose meaningful inputs
    /// are unchanged. The `LazyVStack` re-invokes the `ForEach` row builder on
    /// every scroll tick and hands each card freshly-created closures; without
    /// this gate SwiftUI re-runs every visible row's (2000+ line) body
    /// repeatedly during scroll. Closures and the `profiles` dictionary are
    /// intentionally excluded — closures aren't comparable and behave
    /// identically per row, and per-event engagement still flows through the
    /// `@Observable EngagementBox`, which invalidates regardless of this `==`.
    /// (Inline mention names may resolve a beat later; fine for the scroll win.)
    static func == (lhs: PostCardView, rhs: PostCardView) -> Bool {
        lhs.event.id == rhs.event.id
            && lhs.profile == rhs.profile
            && lhs.engagement == rhs.engagement
            && lhs.expandOnTap == rhs.expandOnTap
            && lhs.ancestorCompact == rhs.ancestorCompact
            && lhs.useAbsoluteTimestamp == rhs.useAbsoluteTimestamp
            && lhs.forcedReplyCount == rhs.forcedReplyCount
            && lhs.showReplyContext == rhs.showReplyContext
            && lhs.replyToLabelOverride == rhs.replyToLabelOverride
            && (lhs.onHideMuted != nil) == (rhs.onHideMuted != nil)
            && lhs.isPrivate == rhs.isPrivate
    }
}
