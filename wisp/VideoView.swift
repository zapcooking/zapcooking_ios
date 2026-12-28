import SwiftUI
import Observation

/// Drives `VideoView`: loads the NIP-71 addressable video by its coordinate
/// via `VideoCache`, extracts the playback metadata via `Nip71`, and
/// maintains the threaded comment list — the same `#a` / `#A` / `#e` / `#E`
/// subscription set `ArticleViewModel` runs, scoped to the video's own
/// coordinate (replies and reactions on 3423x use the `a` tag plus `e`).
/// Deliberately parallel to `ArticleViewModel` rather than a shared base:
/// the two differ in cache (VideoCache vs ArticleCache), metadata parsing,
/// and coordinate kind, and the article side is a stable 1:1 Android port.
@Observable
@MainActor
final class VideoViewModel {
    private(set) var video: NostrEvent?
    private(set) var isLoading = true
    private(set) var metadata: Nip71.Metadata?
    private(set) var hashtags: [String] = []
    /// Flattened NIP-10 reply tree: depth-first order with nesting depth.
    private(set) var comments: [(event: NostrEvent, depth: Int)] = []
    private(set) var isCommentsLoading = false
    /// Profiles for the video author + comment authors, hydrated lazily.
    private(set) var profiles: [String: ProfileData] = [:]

    @ObservationIgnored private var commentEvents: [String: NostrEvent] = [:]
    @ObservationIgnored private var commentsStarted = false
    @ObservationIgnored private var subs: [RelaySubscription] = []
    @ObservationIgnored private var consumeTasks: [Task<Void, Never>] = []
    @ObservationIgnored private var rebuildTask: Task<Void, Never>?
    @ObservationIgnored private var settleTask: Task<Void, Never>?

    // MARK: - Video

    func loadVideo(author: String, dTag: String, kind: Int, relayHints: [String]) async {
        if let cached = VideoCache.shared.cached(author: author, dTag: dTag, kind: kind) {
            parseAndEmit(cached)
        } else if let fetched = await VideoCache.shared.fetch(
            author: author, dTag: dTag, kind: kind, relayHints: relayHints
        ) {
            parseAndEmit(fetched)
        } else if let retried = await VideoCache.shared.refetch(
            author: author, dTag: dTag, kind: kind, relayHints: relayHints, attempt: 1
        ) {
            // One silent broader retry before giving up — mirrors the card's
            // auto-retry and ArticleViewModel's ladder.
            parseAndEmit(retried)
        } else {
            isLoading = false
        }
        guard let loaded = video else { return }
        if profiles[author] == nil {
            let got = await ProfileRepository.shared.ensure([author])
            profiles.merge(got) { _, new in new }
        }
    }

    private func parseAndEmit(_ event: NostrEvent) {
        video = event
        metadata = Nip71.metadata(of: event)
        hashtags = event.tags.filter { $0.count >= 2 && $0[0] == "t" }.map { $0[1] }
        isLoading = false
        // Seed the action bar's like / repost / zap counts.
        EngagementRepository.shared.markVisible(eventId: event.id, author: event.pubkey)
    }

    // MARK: - Comments

    /// Subscribe for comments via the `a`-tag coordinate AND the video's
    /// event id — many clients reply with plain e-tags rather than the
    /// coordinate. Mirrors `ArticleViewModel.loadComments`.
    func loadComments(kind: Int, author: String, dTag: String) {
        guard let videoEvent = video else { return }
        guard !commentsStarted else { return }
        commentsStarted = true
        let coordinate = Nip71.coordinate(of: videoEvent)?.value
            ?? Nip71.Coordinate(kind: kind, pubkey: author, dTag: dTag).value
        isCommentsLoading = true

        Task { [weak self] in
            guard let self else { return }
            let relays = await self.commentRelays(author: author)
            guard !relays.isEmpty else {
                self.isCommentsLoading = false
                return
            }

            // Kind 1 replies and NIP-22 kind-1111 comments, both scopes:
            // `#a` / `#A` for the coordinate, `#e` / `#E` for the id.
            let commentKinds = [1, Nip22.kindComment]
            var aFilter = NostrFilter()
            aFilter.kinds = commentKinds
            aFilter.aTags = [coordinate]
            var rootAFilter = NostrFilter()
            rootAFilter.kinds = commentKinds
            rootAFilter.capitalATags = [coordinate]
            var eFilter = NostrFilter()
            eFilter.kinds = commentKinds
            eFilter.eTags = [videoEvent.id]
            var rootEFilter = NostrFilter()
            rootEFilter.kinds = commentKinds
            rootEFilter.capitalETags = [videoEvent.id]

            let suffix = String(videoEvent.id.prefix(8))
            let aSub = RelayPool.subscribe(relays: relays, filter: aFilter, id: "video-cmt-a-\(suffix)")
            let rootASub = RelayPool.subscribe(relays: relays, filter: rootAFilter, id: "video-cmt-ra-\(suffix)")
            let eSub = RelayPool.subscribe(relays: relays, filter: eFilter, id: "video-cmt-e-\(suffix)")
            let rootESub = RelayPool.subscribe(relays: relays, filter: rootEFilter, id: "video-cmt-re-\(suffix)")
            self.subs = [aSub, rootASub, eSub, rootESub]
            self.consume(aSub)
            self.consume(rootASub)
            self.consume(eSub)
            self.consume(rootESub)

            // No per-sub EOSE plumbing on the persistent pool — a fixed
            // settle window stands in for Android's awaitEoseWithTimeout(5s).
            self.settleTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(5))
                guard !Task.isCancelled else { return }
                self?.isCommentsLoading = false
            }
        }
    }

    /// Author's NIP-65 read relays + the user's top scored relays, with the
    /// global fallbacks when both come back empty. Capped at 12.
    private func commentRelays(author: String) async -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        func append(_ url: String) {
            guard let canon = RelayUrlValidator.canonicalize(url) else { return }
            if seen.insert(canon).inserted { out.append(canon) }
        }
        for url in await RelayListRepository.shared.getReadRelays(author) { append(url) }
        if let me = NostrKey.load()?.pubkey, let board = RelayScoreBoard.load(pubkey: me) {
            for entry in board.scoredRelays.prefix(6) { append(entry.url) }
        }
        if out.isEmpty {
            for url in RelayDefaults.fallbacks { append(url) }
        }
        return Array(out.prefix(12))
    }

    private func consume(_ sub: RelaySubscription) {
        let task = Task { [weak self] in
            for await (event, _) in sub.events {
                guard let self, !Task.isCancelled else { return }
                self.ingest(event)
            }
        }
        consumeTasks.append(task)
    }

    private func ingest(_ event: NostrEvent) {
        guard event.kind == 1 || event.kind == Nip22.kindComment else { return }
        guard commentEvents[event.id] == nil else { return }
        guard !SafetyFilter.shared.shouldDrop(event: event, context: .feed) else { return }
        commentEvents[event.id] = event
        Task { await EventStore.shared.persist([event]) }
        EngagementRepository.shared.markVisible(eventId: event.id, author: event.pubkey)
        scheduleRebuild()
    }

    /// Debounced tree rebuild — comments arrive in bursts after REQ.
    private func scheduleRebuild() {
        rebuildTask?.cancel()
        rebuildTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(100))
            guard !Task.isCancelled else { return }
            self?.rebuildTree()
        }
    }

    /// Same NIP-10 nesting rules as `ArticleViewModel.rebuildTree`.
    private func rebuildTree() {
        let videoId = video?.id
        var parentToChildren: [String: [NostrEvent]] = [:]

        for event in commentEvents.values {
            if event.kind == 1,
               !PrivateInteractionStore.shared.contains(event.id),
               Nip22.isStrayKind1OnComment(event, parentKindOf: { commentEvents[$0]?.kind }) {
                continue
            }
            let replyTarget = Nip10.replyTarget(of: event)
            let parentId: String
            if let replyTarget, commentEvents[replyTarget] != nil, replyTarget != videoId {
                parentId = replyTarget
            } else {
                parentId = "root"
            }
            parentToChildren[parentId, default: []].append(event)
        }

        for key in parentToChildren.keys {
            parentToChildren[key]?.sort { $0.createdAt < $1.createdAt }
        }

        var result: [(event: NostrEvent, depth: Int)] = []
        var visited = Set<String>()

        func dfs(_ parentId: String, _ depth: Int) {
            for child in parentToChildren[parentId] ?? [] {
                guard visited.insert(child.id).inserted else { continue }
                result.append((event: child, depth: depth))
                dfs(child.id, depth + 1)
            }
        }
        dfs("root", 0)

        if visited.count < commentEvents.count {
            let orphans = commentEvents.values
                .filter { !visited.contains($0.id) }
                .sorted { $0.createdAt < $1.createdAt }
            for orphan in orphans where visited.insert(orphan.id).inserted {
                result.append((event: orphan, depth: 0))
                dfs(orphan.id, 1)
            }
        }

        comments = result
        hydrateProfiles(for: result.map(\.event.pubkey))
    }

    private func hydrateProfiles(for pubkeys: [String]) {
        let missing = Array(Set(pubkeys.filter { profiles[$0] == nil }))
        guard !missing.isEmpty else { return }
        Task { [weak self] in
            let got = await ProfileRepository.shared.ensure(missing)
            guard let self, !got.isEmpty else { return }
            self.profiles.merge(got) { _, new in new }
        }
    }

    // MARK: - Teardown

    func cancel() {
        for sub in subs { sub.cancel() }
        subs.removeAll()
        for task in consumeTasks { task.cancel() }
        consumeTasks.removeAll()
        rebuildTask?.cancel()
        settleTask?.cancel()
        commentsStarted = false
    }
}

/// Full-screen player page for a NIP-71 addressable video (Divine shorts,
/// kinds 34235/34236). Skeleton mirrors `ArticleView`: custom top bar, the
/// inline player header, title + hashtags + byline, the shared
/// `ArticleActionBar`, then the threaded comment list. A reels-style swipe
/// pager is a later, separate decision.
struct VideoView: View {
    let route: VideoRoute
    let keypair: Keypair
    @Binding var path: NavigationPath

    @State private var viewModel = VideoViewModel()
    @State private var bitePage = BitePage()
    @Environment(\.dismiss) private var dismiss
    @Environment(AppSettings.self) private var settings

    /// For a Bite, whether its creator deleted it. Anything else is always shown.
    private var biteLook: BitePage.Look {
        guard FeatureFlags.bitesEnabled, BiteRules.clipKinds.contains(viewModel.video?.kind ?? route.kind) else { return .shown }
        return bitePage.look(at: viewModel.video, link: "\(BiteRules.kind):\(route.author):\(route.dTag)")
    }

    private var isCovered: Bool { viewModel.video.map(SensitivePosts.shared.isCovered) ?? false }

    private var activeUserIsWatchOnly: Bool {
        NostrKey.isWatchOnly(pubkey: keypair.pubkey)
    }

    var body: some View {
        VStack(spacing: 0) {
            topBar
            content
        }
        .background(Color.wispBackground)
        .toolbar(.hidden, for: .navigationBar)
        .task(id: route) {
            await viewModel.loadVideo(
                author: route.author,
                dTag: route.dTag,
                kind: route.kind,
                relayHints: route.relayHints
            )
            viewModel.loadComments(kind: route.kind, author: route.author, dTag: route.dTag)
        }
        // The video this view was drawn with. A saved one is there before this first runs, and asking
        // for it then would ask the relays twice: again once the id has changed.
        .task(id: viewModel.video?.id) { [video = viewModel.video] in
            guard let video, BitePage.isClip(video) else { return }
            await bitePage.check(video, seenOn: route.relayHints + BiteTrail.shared.relays(of: video))
        }
        .onDisappear { viewModel.cancel() }
    }

    // MARK: - Top bar

    private var topBar: some View {
        HStack(spacing: 12) {
            BackChevronButton { dismiss() }
            Text((biteLook == .shown && !isCovered ? viewModel.metadata?.title : nil) ?? "Video")
                .font(AppFont.titleMedium)
                .foregroundStyle(Color.wispOnSurface)
                .lineLimit(1)
            Spacer(minLength: 0)
            if let video = viewModel.video, biteLook == .shown {
                overflowMenu(video)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Color.wispBackground)
    }

    @ViewBuilder
    private func overflowMenu(_ video: NostrEvent) -> some View {
        Menu {
            if video.pubkey != keypair.pubkey {
                Button {
                    ReportPresenter.shared.present(.event(video))
                } label: {
                    Label("Report", systemImage: "flag")
                }
                Button(role: .destructive) {
                    MuteRepository.shared.blockUser(
                        video.pubkey, context: .event(id: video.id, kind: video.kind)
                    )
                } label: {
                    Label("Block User", systemImage: "person.crop.circle.badge.xmark")
                }
            } else if BitePage.isClip(video), BiteDelete.isOffered(video, to: keypair) {
                Button(role: .destructive) {
                    BiteDelete.shared.open(video, seenOn: route.relayHints + BiteTrail.shared.relays(of: video), by: keypair)
                } label: {
                    Label(BitesText.delete, systemImage: "trash")
                }
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(Color.wispOnSurface)
                // Only the dots themselves could be tapped without it: 18 by 6 points.
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
                .accessibilityLabel(ActionRowName.moreOptions.spoken())
        }
    }

    // MARK: - Content

    @ViewBuilder
    private var content: some View {
        if viewModel.isLoading {
            VStack {
                Spacer()
                ProgressView().tint(Color.wispPrimary)
                Spacer()
            }
            .frame(maxWidth: .infinity)
        } else if biteLook != .shown {
            BitePageView(look: biteLook) { path.append(BitesRoute()) }
        } else if let video = viewModel.video {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if isCovered {
                        SensitiveCover(event: video)
                            .padding(.horizontal, 16)
                            .padding(.top, 8)
                    } else {
                        player(video)
                    }
                    byline(video)
                    if BitePage.isClip(video) {
                        BitePageLinks(clip: video) { path.append(RecipeRoute(author: $0.author, dTag: $0.dTag)) } moreBites: {
                            path.append(BitesRoute())
                        }
                    }
                    if !activeUserIsWatchOnly {
                        Divider()
                            .padding(.horizontal, 16)
                            .padding(.vertical, 8)
                        ArticleActionBar(
                            article: video,
                            keypair: keypair,
                            replyCount: viewModel.comments.count,
                            authorProfile: viewModel.profiles[video.pubkey],
                            zapsOnPosts: ZapGate.postZapVisible(recipientLud16: viewModel.profiles[video.pubkey]?.lud16)
                        )
                        .padding(.horizontal, 8)
                    }
                    commentsSection
                    Spacer().frame(height: 32)
                }
            }
        } else {
            VStack {
                Spacer()
                Text("Video not found")
                    .font(AppFont.bodyLarge)
                    .foregroundStyle(Color.wispOnSurfaceVariant)
                Spacer()
            }
            .frame(maxWidth: .infinity)
        }
    }

    // MARK: - Player + header

    @ViewBuilder
    private func player(_ video: NostrEvent) -> some View {
        if let meta = viewModel.metadata {
            VStack(alignment: .leading, spacing: 0) {
                InlineVideoView(meta: meta.primary)
                    .modifier(AltAccessibilityLabel(label: meta.alt ?? meta.title ?? "Video"))
            }
            .padding(.top, 8)
        } else {
            RoundedRectangle(cornerRadius: 12)
                .fill(Color.wispSurfaceVariant.opacity(0.4))
                .frame(height: 180)
                .overlay(
                    Image(systemName: "video.slash")
                        .foregroundStyle(.secondary)
                )
                .padding(.horizontal, 16)
                .padding(.top, 8)
        }
    }

    @ViewBuilder
    private func byline(_ video: NostrEvent) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if let title = viewModel.metadata?.title, !title.isEmpty, !isCovered {
                Text(title)
                    .font(AppFont.scaled(22, weight: .semibold))
                    .foregroundStyle(Color.wispOnSurface)
            }
            if !viewModel.hashtags.isEmpty, !isCovered {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(viewModel.hashtags, id: \.self) { tag in
                            Button {
                                path.append(HashtagFeedRoute(tag: tag))
                            } label: {
                                Text("#\(tag)")
                                    .font(AppFont.labelSmall)
                                    .foregroundStyle(Color.zapInteractive)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 3)
                                    .background(Color.zapSubtleFill, in: Capsule())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
            HStack(spacing: 8) {
                Button {
                    path.append(ProfileRoute(pubkey: video.pubkey))
                } label: {
                    HStack(spacing: 8) {
                        CachedAvatarView(url: viewModel.profiles[video.pubkey]?.picture, size: 32)
                        VStack(alignment: .leading, spacing: 1) {
                            EmojiText(
                                viewModel.profiles[video.pubkey]?.displayString
                                    ?? Nip19.shortNpub(hex: video.pubkey),
                                emojiMap: viewModel.profiles[video.pubkey]?.emojiMap ?? [:],
                                textStyle: .subheadline,
                                weight: .semibold,
                                color: UIColor(Color.wispOnSurface)
                            )
                            Text(Self.formatVideoDate(video))
                                .font(AppFont.bodySmall)
                                .foregroundStyle(Color.wispOnSurfaceVariant)
                        }
                    }
                }
                .buttonStyle(.plain)
                Spacer(minLength: 0)
                if let duration = viewModel.metadata?.duration {
                    Label(Self.formatDuration(duration), systemImage: "video")
                        .font(AppFont.labelSmall)
                        .foregroundStyle(Color.wispOnSurfaceVariant)
                }
            }
            if !isCovered,
               let description = Self.description(viewModel.metadata) {
                Text(description)
                    .font(AppFont.bodySmall)
                    .foregroundStyle(Color.wispOnSurfaceVariant)
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 12)
    }

    /// The video's `alt` text, unless the title above it says the same. A Bite's only repeats it.
    static func description(_ video: Nip71.Metadata?) -> String? {
        guard let alt = video?.alt, let title = video?.title,
              !alt.isEmpty, alt != title, alt != BiteTemplate.alt(title) else { return nil }
        return alt
    }

    static func formatDuration(_ seconds: TimeInterval) -> String {
        let total = Int(seconds.rounded())
        if total >= 3600 {
            return String(format: "%d:%02d:%02d", total / 3600, (total % 3600) / 60, total % 60)
        }
        return String(format: "%d:%02d", total / 60, total % 60)
    }

    /// `published_at` is Divine's canonical publish time; fall back to the
    /// event's own timestamp.
    static func formatVideoDate(_ video: NostrEvent) -> String {
        let epoch = video.tags.first(where: { $0.count >= 2 && $0[0] == "published_at" })
            .flatMap { Int($0[1]) } ?? video.createdAt
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter.string(from: Date(timeIntervalSince1970: TimeInterval(epoch)))
    }

    // MARK: - Comments

    @ViewBuilder
    private var commentsSection: some View {
        Divider()
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
        HStack(spacing: 8) {
            Text("Comments")
                .font(AppFont.titleMedium)
                .foregroundStyle(Color.wispOnSurface)
            if !viewModel.comments.isEmpty {
                Text("(\(viewModel.comments.count))")
                    .font(AppFont.titleMedium)
                    .foregroundStyle(Color.wispOnSurfaceVariant)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)

        if viewModel.isCommentsLoading && viewModel.comments.isEmpty {
            HStack {
                Spacer()
                ProgressView()
                    .tint(Color.wispPrimary)
                    .padding(8)
                Spacer()
            }
            .padding(.vertical, 16)
        }

        ForEach(viewModel.comments, id: \.event.id) { comment in
            PostCardView(
                event: comment.event,
                profile: viewModel.profiles[comment.event.pubkey],
                profiles: viewModel.profiles,
                onProfileTap: { pk in path.append(ProfileRoute(pubkey: pk)) },
                onNoteTap: { eid in
                    path.append(ThreadRoute(eventId: eid, authorPubkey: comment.event.pubkey))
                },
                onHashtagTap: { tag in path.append(HashtagFeedRoute(tag: tag)) }
            )
            .padding(.leading, CGFloat(min(comment.depth, 4)) * 24)
        }
    }
}
