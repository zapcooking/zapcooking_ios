import SwiftUI

/// The loaded body of a NIP-71 video card: poster (imeta `image`) with play
/// affordance and duration badge, or the player for a video with no page of
/// its own, SHORT/VIDEO badge + title, author footer.
/// Mirrors `ArticleCardView`'s card shape.
///
/// Two callers:
/// - `VideoCardView` (below) after it resolves a `nostr:naddr…` embed;
/// - `QuotedNoteView` / `PostCardView` when the event is already in hand
///   (`linked: false` — the surrounding tap wrapper owns navigation, same
///   contract as `ArticleFeedPreview(linked:)`).
struct VideoCardContent: View {
    let event: NostrEvent
    let profiles: [String: ProfileData]
    var onProfileTap: ((String) -> Void)? = nil
    /// When true the card itself is the tap target and pushes `VideoRoute`.
    var linked: Bool = true

    var body: some View {
        Group {
            if linked, let route = VideoRoute(event: event) {
                NavigationLink(value: route) {
                    card
                }
                .buttonStyle(.plain)
            } else {
                card
            }
        }
        // Warm the coordinate cache so tapping through to `VideoView` — and
        // a later open of the same naddr — resolves without a relay
        // round-trip. Idempotent; the newest revision wins.
        .onAppear { VideoCache.shared.store(event) }
        .padding(.vertical, 6)
    }

    /// A video with no page of its own (kinds 21 and 22) has nowhere else to play.
    static func playsInPlace(_ event: NostrEvent) -> Bool {
        Nip71.isVideoKind(event.kind) && VideoRoute(event: event) == nil
    }

    private var profile: ProfileData? {
        profiles[event.pubkey] ?? ProfileRepository.shared.get(event.pubkey)
    }

    private var card: some View {
        let covered = SensitivePosts.shared.isCovered(event)
        let meta = Nip71.metadata(of: event)
        return VStack(alignment: .leading, spacing: 0) {
            if covered {
                // Show is on the clip's own page, which the card opens.
                Image(systemName: "eye.slash")
                    .font(.title2)
                    .foregroundStyle(Color.wispOnSurfaceVariant)
                    .frame(maxWidth: .infinity, minHeight: 120)
                    .background(Color.wispSurfaceVariant.opacity(0.4))
                    .accessibilityHidden(true)
            } else if let meta, Self.playsInPlace(event) {
                InlineVideoView(meta: meta.primary)
                    .modifier(AltAccessibilityLabel(label: meta.alt ?? meta.title ?? "Video"))
            } else {
                poster(meta)
            }
            VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .center, spacing: 8) {
                    Text(badge(meta))
                        .font(AppFont.labelSmall)
                        .foregroundStyle(Color.zapInteractive)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.zapSubtleFill, in: RoundedRectangle(cornerRadius: 4))
                    Text(covered ? SensitivePosts.label : meta?.title ?? "Video")
                        .font(AppFont.scaled(14, weight: .semibold))
                        .foregroundStyle(Color.wispOnSurface)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                HStack(spacing: 0) {
                    // Author name + avatar route to the profile; the rest of
                    // the card opens the video via the surrounding link.
                    Button {
                        onProfileTap?(event.pubkey)
                    } label: {
                        HStack(spacing: 6) {
                            CachedAvatarView(url: profile?.picture, size: 20)
                            EmojiText(
                                profile?.displayString ?? Nip19.shortNpub(hex: event.pubkey),
                                emojiMap: profile?.emojiMap ?? [:],
                                textStyle: .caption1,
                                weight: .medium,
                                color: UIColor(Color.wispOnSurfaceVariant)
                            )
                        }
                    }
                    .buttonStyle(.plain)
                    Text(" · \(ArticleCardView.formatQuotedTimestamp(meta?.publishedAt ?? event.createdAt))")
                        .font(AppFont.scaled(12, weight: .medium))
                        .foregroundStyle(Color.wispOnSurfaceVariant.opacity(0.7))
                    Spacer(minLength: 0)
                }
                .padding(.top, 6)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.wispSurface)
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .stroke(Color.wispOutline, lineWidth: 1)
        )
    }

    @ViewBuilder
    private func poster(_ meta: Nip71.Metadata?) -> some View {
        ZStack {
            Color.wispSurfaceVariant.opacity(0.4)
            if let posterUrl = meta?.primary.posterUrl, let url = URL(string: posterUrl) {
                RetryingAsyncImage(
                    url: url,
                    content: { image in
                        image
                            .resizable()
                            .scaledToFill()
                    },
                    loading: {
                        Rectangle().fill(Color.clear)
                    },
                    failure: {
                        Rectangle().fill(Color.clear)
                    }
                )
                .croppedToFrame()
            }
            Image(systemName: "play.circle.fill")
                .font(.system(size: 44))
                .foregroundStyle(.white.opacity(0.9))
                .shadow(radius: 4)
        }
        .aspectRatio(posterAspect(meta?.primary.dimension), contentMode: .fit)
        .frame(maxWidth: .infinity)
        .clipped()
        .overlay(alignment: .bottomTrailing) {
            if let duration = meta?.duration {
                Text(Self.formatDuration(duration))
                    .font(.caption2.weight(.semibold))
                    .monospacedDigit()
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(.black.opacity(0.65), in: RoundedRectangle(cornerRadius: 4))
                    .foregroundStyle(.white)
                    .padding(8)
            }
        }
        .accessibilityLabel(meta?.alt ?? meta?.title ?? "Video")
    }

    /// imeta `dim` when usable; portrait sources clamp to 4:5 like
    /// `InlineVideoView`, so a 9:16 short doesn't tower over the feed.
    private func posterAspect(_ dimension: String?) -> CGFloat {
        guard let ratio = ContentParser.parseAspectRatio(dimension), ratio > 0 else { return 16.0 / 9.0 }
        return max(ratio, 4.0 / 5.0)
    }

    static func formatDuration(_ seconds: TimeInterval) -> String {
        let total = Int(seconds.rounded())
        return String(format: "%d:%02d", total / 60, total % 60)
    }

    private func badge(_ meta: Nip71.Metadata?) -> String {
        guard let meta else { return "VIDEO" }
        return meta.isShort ? "SHORT" : "VIDEO"
    }
}

/// Rich preview card for a NIP-71 video referenced inside note content via
/// `nostr:naddr1…`. State machine mirrors `ArticleCardView`: loading →
/// loaded / missing (tap-to-retry with one silent auto-retry) plus blocked /
/// safety-hidden stubs so filtered authors never render.
struct VideoCardView: View {
    let dTag: String
    let author: String
    /// The coordinate's kind when the naddr carried one; anything else falls
    /// back to querying both addressable video kinds.
    var kind: Int? = nil
    let relayHints: [String]
    let profiles: [String: ProfileData]
    var onProfileTap: ((String) -> Void)? = nil

    @State private var event: NostrEvent?
    @State private var loaded = false
    @State private var blocked = false
    @State private var safetyHidden = false
    @State private var profile: ProfileData?
    @State private var attempt: Int = 0

    /// One silent redundancy retry on initial miss — broadens the relay set
    /// without making the user tap. Matches `ArticleCardView`.
    private static let autoRetryAttempts = 1

    private var fetchKind: Int {
        Nip71.isVideoKind(kind) ? kind! : Nip71.kindAddressableShortVideo
    }

    var body: some View {
        Group {
            if blocked {
                stubCard(icon: "nosign", text: "Video from a blocked user")
            } else if safetyHidden {
                stubCard(icon: "eye.slash", text: "Video hidden by your safety filters")
            } else if let event {
                VideoCardContent(
                    event: event,
                    profiles: profiles,
                    onProfileTap: onProfileTap
                )
                .onAppear { if BitePage.isClip(event) { BiteTrail.shared.link(to: event, names: relayHints) } }
            } else if loaded {
                missingCard
            } else {
                loadingCard
            }
        }
        .task(id: TaskKey(dTag: dTag, author: author, attempt: attempt)) { await load() }
        // Re-gate in place on safety-filter snapshot installs — same
        // rationale as ArticleCardView.
        .onReceive(NotificationCenter.default.publisher(for: .safetyFilterChanged)) { _ in
            if let event,
               SafetyFilter.shared.shouldDrop(event: event, context: .feed) {
                self.event = nil
                safetyHidden = true
                loaded = true
            } else if safetyHidden {
                safetyHidden = false
                loaded = false
                attempt += 1
            }
        }
    }

    /// Composite key so a retry (attempt bump) re-runs `.task` the same way a
    /// coordinate change does.
    private struct TaskKey: Hashable {
        let dTag: String
        let author: String
        let attempt: Int
    }

    // MARK: - States

    private var loadingCard: some View {
        HStack(spacing: 8) {
            ProgressView()
                .controlSize(.small)
                .tint(Color.wispOnSurfaceVariant)
            Text("Loading video…")
                .font(AppFont.bodyMedium)
                .foregroundStyle(Color.wispOnSurfaceVariant)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.wispSurface)
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .stroke(Color.wispOutline, lineWidth: 1)
        )
        .padding(.vertical, 6)
    }

    private func stubCard(icon: String, text: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon)
                .foregroundStyle(.secondary)
            Text(text)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.wispSurfaceVariant.opacity(0.3))
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .stroke(Color.wispSurfaceVariant, lineWidth: 1)
        )
        .padding(.vertical, 6)
        .accessibilityLabel(text)
    }

    private var missingCard: some View {
        Button {
            attempt += 1
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "video")
                    .foregroundStyle(.secondary)
                Text("Video not found")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 8)
                Image(systemName: "arrow.clockwise")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Color.zapInteractive)
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.wispSurfaceVariant.opacity(0.3))
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .overlay(
                RoundedRectangle(cornerRadius: 12)
                    .stroke(Color.wispSurfaceVariant, lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
        .padding(.vertical, 6)
        .accessibilityLabel("Video not found. Tap to retry.")
    }

    // MARK: - Loading

    private func load() async {
        if SafetyFilter.shared.snapshot.isBlocked(author) {
            blocked = true
            loaded = true
            return
        }
        if let cached = VideoCache.shared.cached(author: author, dTag: dTag, kind: fetchKind) {
            if SafetyFilter.shared.shouldDrop(event: cached, context: .feed) {
                self.safetyHidden = true
                self.loaded = true
                return
            }
            self.event = cached
            self.profile = profiles[author] ?? ProfileRepository.shared.get(author)
            loaded = true
            return
        }
        // Re-enter the loading state so a tap-to-retry hides the missing
        // card while the next attempt is in flight.
        loaded = false
        event = nil

        let result: NostrEvent?
        if attempt == 0 {
            result = await VideoCache.shared.fetch(
                author: author, dTag: dTag, kind: fetchKind, relayHints: relayHints
            )
        } else {
            // Brief backoff before broader retries — same curve as
            // ArticleCardView.
            let delay = min(3.0, 0.75 * Double(attempt))
            try? await Task.sleep(for: .seconds(delay))
            if Task.isCancelled { return }
            result = await VideoCache.shared.refetch(
                author: author,
                dTag: dTag,
                kind: fetchKind,
                relayHints: relayHints,
                attempt: attempt
            )
        }
        if Task.isCancelled { return }

        if let result {
            if SafetyFilter.shared.shouldDrop(event: result, context: .feed) {
                self.safetyHidden = true
                self.loaded = true
                return
            }
            self.event = result
            self.profile = profiles[author] ?? ProfileRepository.shared.get(author)
            loaded = true
            // The card may render before the author's profile has resolved —
            // hydrate it in the background so the footer fills in.
            if self.profile == nil {
                Task {
                    let got = await ProfileRepository.shared.ensure([author])
                    if let p = got[author] { self.profile = p }
                }
            }
            return
        }
        if attempt < Self.autoRetryAttempts {
            attempt += 1
        } else {
            loaded = true
        }
    }
}
