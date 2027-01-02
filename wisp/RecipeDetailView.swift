import SwiftUI

/// Recipe reader — branched from `ArticleView`. Hero, summary, prep / cook /
/// servings chips, chef's notes, scaled ingredients, numbered directions,
/// reused engagement bar.
///
/// Author edit opens ``RecipeComposeView``. Author delete (Concern 3.2)
/// lives on this screen's overflow — the only delete entry point, Android
/// parity (`RecipeDetailScreen.kt`: the Published tile has no delete). On
/// success it calls `RecipeRepository.removeRecipe(coordinate:asOf:)` for
/// the instant eviction, then `RecipeFeedViewModel.refresh()` +
/// `refreshAuthoredFeed()` — `RecipeRepository.ingest` drops non-recipes,
/// so the blanked replacement cannot evict the live card on its own.
///
/// Save (Concern 3.1b): any signed-in user. Tap the action-bar bookmark to
/// toggle the default Saved list; long-press (Android) or overflow
/// "Save to collection…" (iOS extra, discoverability) opens the checklist
/// picker. Watch-only: reply / react / zap stay hidden (same as
/// `ArticleView`); a bookmark-only control stays visible and routes
/// through the needs-key toast (deliberate divergence from Android's
/// silent no-op).
///
/// Share / Share in Note / Copy Link / Copy Event ID (#222) sit in every
/// overflow variant (author, non-author, watch-only) via `RecipeShare`, the
/// builder `ArticleView` uses. Share in Note needs a signing key.
///
/// Contract (`ZAPCOOKING_IOS_BUILD.md` §Phase 1 / 1.3):
/// - Recipe bytes from `RecipeRepository` via `RecipeDetailViewModel`.
/// - Nourish scores are an independent pantry read (Concern 3.5); a miss
///   is quiet absence. With `nourishScoringEnabled` on, a recipe that pantry
///   says has no score gets a button to make one (`NourishScorer`).
/// - Scale chips ½× / 1× / 2× / 3×; servings scale, prep / cook do not.
/// - Zap affordance follows `ZapGate.postZapVisible()` (Gate 0-F / §4.8).
/// - Cook mode is Concern 1.8b — launched from this screen, snapshotted
///   at the current scale. Android's equivalent button is unwired.
/// Which engagement bar a recipe detail shows. Watch-only accounts get the
/// bookmark-only bar — no reply / react / zap control is rendered at all, so
/// the zap route is unreachable from a recipe without a signing key.
enum RecipeEngagementBar: Equatable {
    case bookmarkOnly
    case full

    static func of(watchOnly: Bool) -> RecipeEngagementBar {
        watchOnly ? .bookmarkOnly : .full
    }
}

struct RecipeDetailView: View {
    let route: RecipeRoute
    let keypair: Keypair
    @Binding var path: NavigationPath

    @State private var viewModel = RecipeDetailViewModel()
    @State private var comments = RecipeCommentsViewModel()
    @State private var nourishScorer = NourishScorer.shared
    @State private var cookSession: CookModeSession?
    @State private var composeSession: RecipeComposeSession?
    @State private var muteRepo = MuteRepository.shared
    /// Delete-propagation hook (Concern 3.2, contract 1): a thin observer
    /// over `RecipeRepository.shared`, used only to `refresh()` after a
    /// successful delete so the card leaves the feed without relaunch.
    @State private var feedVM = RecipeFeedViewModel()
    @State private var showDeleteConfirm = false
    @State private var showCollectionPicker = false
    @State private var isDeleting = false
    @State private var deleteFailureMessage: String?
    @Environment(\.dismiss) private var dismiss
    @Environment(ComposePresenter.self) private var composePresenter: ComposePresenter?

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
            await viewModel.load(author: route.author, dTag: route.dTag)
            RecipeBookmarkRepository.shared.paintFromCache(pubkey: keypair.pubkey)
            if !RecipeBookmarkRepository.shared.hasLoaded, !RecipeBookmarkRepository.shared.isLoading {
                await RecipeBookmarkRepository.shared.load(pubkey: keypair.pubkey)
            }
        }
        .onChange(of: viewModel.event?.id) { _, _ in
            if let event = viewModel.event {
                EngagementRepository.shared.markVisible(eventId: event.id, author: event.pubkey)
            }
        }
        .task(id: route) {
            // Its own task: the recipe never waits for its comments.
            guard FeatureFlags.recipeCommentsEnabled else { return }
            await comments.load(author: route.author, dTag: route.dTag)
        }
        .modifier(RecipeCommentsUpdates(comments: comments))
        .onDisappear {
            viewModel.cancel()
            comments.stop()
        }
        .nourishScoring(nourishScorer, key: nourishKey, step: nourishStep)
        .onReceive(NotificationCenter.default.publisher(for: .contentHidden)) { _ in
            if let event = viewModel.event, ReportedContent.shared.isHidden(event) {
                dismiss()
            }
        }
        .fullScreenCover(item: $cookSession) { session in
            CookModeView(session: session)
        }
        .fullScreenCover(item: $composeSession) { session in
            RecipeComposeView(
                keypair: keypair,
                session: session,
                onPublished: { author, dTag in
                    composeSession = nil
                    if author != route.author || dTag != route.dTag {
                        path.append(RecipeRoute(author: author, dTag: dTag))
                    } else {
                        Task { await viewModel.load(author: route.author, dTag: route.dTag) }
                    }
                },
                onDismiss: { composeSession = nil }
            )
        }
        // Android `RecipeDetailScreen.kt` delete dialog, copy verbatim.
        .alert("Delete recipe?", isPresented: $showDeleteConfirm) {
            Button("Delete", role: .destructive) {
                Task { await performDelete() }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Send a deletion request to relays for this recipe? This cannot be guaranteed, and there's no undo.")
        }
        .alert(
            "Couldn't delete recipe",
            isPresented: Binding(
                get: { deleteFailureMessage != nil },
                set: { if !$0 { deleteFailureMessage = nil } }
            )
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(deleteFailureMessage ?? "")
        }
        .sheet(isPresented: $showCollectionPicker) {
            if let event = viewModel.event {
                RecipeListChooserSheet(event: event, keypair: keypair) {
                    showCollectionPicker = false
                }
            }
        }
    }

    /// Contract 1 (Concern 3.2): after `RecipePublisher.delete` returns,
    /// evict the coordinate from every repository session, then refresh the
    /// feed and the authored (Published) session — the recipe disappears
    /// from the feed, detail, and Published without relaunch.
    private func performDelete() async {
        guard let event = viewModel.event, !isDeleting else { return }
        isDeleting = true
        defer { isDeleting = false }
        do {
            switch try await RecipePublisher.shared.delete(event: event, keypair: keypair) {
            case .deleted:
                let repository = RecipeRepository.shared
                repository.removeRecipe(
                    coordinate: RecipeRepository.coordinate(event),
                    asOf: event.createdAt
                )
                await feedVM.refresh()
                repository.refreshAuthoredFeed()
                dismiss()
            case .error(let message):
                deleteFailureMessage = message
            }
        } catch {
            deleteFailureMessage = "Couldn't delete this recipe — \(error.localizedDescription)."
        }
    }

    /// Deliberate iOS extra vs Android (ActionBar long-press only): the
    /// overflow item opens the same picker sheet so Save is discoverable
    /// without knowing to long-press.
    private var saveToCollectionButton: some View {
        Button {
            openCollectionPicker()
        } label: {
            Label("Save to collection…", systemImage: "bookmark")
        }
        .accessibilityIdentifier("save-to-collection")
    }

    private func openCollectionPicker() {
        switch RecipeSaveGate.of(keypair: keypair) {
        case .needsKey:
            RecipeSaveActions.presentNeedsKey()
        case .canWrite:
            showCollectionPicker = true
        }
    }

    /// Share / copy actions, in every overflow variant (author, non-author,
    /// watch-only). Hidden when the event cannot be encoded, rather than
    /// offering a dead link.
    ///
    /// - Share / Copy Link: the zap.cooking web URL.
    /// - Share in Note: opens the quote composer, which embeds the recipe as
    ///   `nostr:naddr` in a new kind-1. Needs a signing key, so watch-only
    ///   accounts do not get it.
    /// - Copy Event ID: the `naddr`, which keeps pointing at the recipe after
    ///   the author edits it (an event id names one revision).
    @ViewBuilder
    private func shareButtons(_ event: NostrEvent) -> some View {
        if let link = RecipeShare.url(for: event), let naddr = RecipeShare.naddr(for: event) {
            Button {
                // Next runloop tick, as `ArticleView` does: the menu is still
                // the top presenter until its dismissal settles, and a share
                // sheet presented under it goes nowhere.
                DispatchQueue.main.async {
                    ShareSheetPresenter.present(url: link)
                }
            } label: {
                Label("Share", systemImage: "square.and.arrow.up")
            }
            .accessibilityIdentifier("share-recipe")
            if !activeUserIsWatchOnly {
                Button {
                    composePresenter?.openQuote(event)
                } label: {
                    Label("Share in Note", systemImage: "square.and.pencil")
                }
                .accessibilityIdentifier("share-recipe-in-note")
            }
            Button {
                UIPasteboard.general.string = link
                QuickFollowToast.shared.show("Link copied")
            } label: {
                Label("Copy Link", systemImage: "link")
            }
            .accessibilityIdentifier("copy-recipe-link")
            Button {
                UIPasteboard.general.string = naddr
                QuickFollowToast.shared.show("Event ID copied")
            } label: {
                Label("Copy Event ID", systemImage: "lanyardcard")
            }
            .accessibilityIdentifier("copy-recipe-event-id")
        }
    }

    private var overflowLabel: some View {
        Image(systemName: "ellipsis")
            .font(.system(size: 17, weight: .semibold))
            .foregroundStyle(Color.wispOnSurface)
            .frame(width: 44, height: 44)
            .contentShape(Rectangle())
    }

    private var topBar: some View {
        HStack(spacing: 12) {
            BackChevronButton { dismiss() }
            Text(viewModel.recipe?.title ?? "Recipe")
                .font(AppFont.titleMedium)
                .foregroundStyle(Color.wispOnSurface)
                .lineLimit(1)
            Spacer(minLength: 0)
            if canStartCooking {
                Button(action: startCooking) {
                    // The cooking pot the web nav used before Gadgets took its
                    // slot (Phosphor `CookingPot`, bold).
                    Image("ZapCookingPot")
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(width: 22, height: 22)
                        .foregroundStyle(Color.wispPrimary)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Start cooking")
                .accessibilityIdentifier("start-cooking")
            }
            if let event = viewModel.event,
               event.pubkey == keypair.pubkey,
               !activeUserIsWatchOnly {
                Button {
                    composeSession = .edit(event)
                } label: {
                    Text("Edit")
                        .font(AppFont.bodyMedium)
                        .foregroundStyle(Color.wispPrimary)
                        .frame(height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Edit recipe")
                .accessibilityIdentifier("edit-recipe")

                Menu {
                    shareButtons(event)
                    saveToCollectionButton
                    Button(role: .destructive) {
                        showDeleteConfirm = true
                    } label: {
                        Label("Delete", systemImage: "trash")
                    }
                    .accessibilityIdentifier("delete-recipe")
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(Color.wispOnSurface)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .disabled(isDeleting)
                .accessibilityLabel("Recipe actions")
                .accessibilityIdentifier("recipe-author-overflow")
            }
            if let event = viewModel.event, event.pubkey != keypair.pubkey {
                Menu {
                    shareButtons(event)
                    saveToCollectionButton
                    Button(role: .destructive) {
                        ReportPresenter.shared.present(.event(event))
                    } label: {
                        Label("Report", systemImage: "flag")
                    }
                    .accessibilityIdentifier("report-recipe")
                    let blocked = muteRepo.isBlocked(event.pubkey)
                    Button(role: blocked ? nil : .destructive) {
                        if blocked {
                            muteRepo.unblockUser(event.pubkey)
                        } else {
                            muteRepo.blockUser(event.pubkey, context: .event(id: event.id, kind: event.kind))
                        }
                    } label: {
                        Label(
                            blocked ? "Unmute User" : "Mute User",
                            systemImage: blocked ? "person.crop.circle.badge.checkmark" : "person.crop.circle.badge.xmark"
                        )
                    }
                    .accessibilityIdentifier("block-recipe")
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(Color.wispOnSurface)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("Recipe actions")
                .accessibilityIdentifier("recipe-overflow")
            }
            // Watch-only on their own pubkey: no edit / delete, but sharing
            // still works.
            if let event = viewModel.event,
               event.pubkey == keypair.pubkey,
               activeUserIsWatchOnly {
                Menu {
                    shareButtons(event)
                } label: {
                    overflowLabel
                }
                .accessibilityLabel("Recipe actions")
                .accessibilityIdentifier("recipe-overflow")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Color.wispBackground)
    }

    @ViewBuilder
    private var content: some View {
        if viewModel.isLoading && viewModel.recipe == nil {
            VStack {
                Spacer()
                ProgressView().tint(Color.wispPrimary)
                Spacer()
            }
            .frame(maxWidth: .infinity)
        } else if viewModel.notFound && viewModel.recipe == nil {
            VStack {
                Spacer()
                Text("Recipe not found")
                    .font(AppFont.bodyLarge)
                    .foregroundStyle(Color.wispOnSurfaceVariant)
                Spacer()
            }
            .frame(maxWidth: .infinity)
        } else if let recipe = viewModel.recipe, let event = viewModel.event {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    header(recipe, event: event)
                    chips
                    scaleRow
                    if let notes = recipe.content.chefNotes, !notes.isEmpty {
                        sectionTitle("Chef's notes")
                        Text(notes)
                            .font(AppFont.bodyLarge)
                            .foregroundStyle(Color.wispOnSurface)
                            .padding(.horizontal, 16)
                            .padding(.bottom, 16)
                    }
                    ingredientsSection
                    directionsSection
                    if canStartCooking {
                        startCookingButton
                    }
                    if let extra = recipe.content.additionalMarkdown, !extra.isEmpty {
                        sectionTitle("Additional resources")
                        Text(extra)
                            .font(AppFont.bodyLarge)
                            .foregroundStyle(Color.wispOnSurface)
                            .padding(.horizontal, 16)
                            .padding(.bottom, 16)
                    }
                    nourishSection
                    Divider()
                        .padding(.horizontal, 16)
                        .padding(.vertical, 8)
                    engagementBar(event)
                    if FeatureFlags.recipeCommentsEnabled { commentsSection(event) }
                    Spacer().frame(height: 32)
                }
            }
        }
    }

    private var nourishKey: String { NourishScorer.key(author: route.author, dTag: route.dTag) }

    /// Nil while scoring is off or has nothing to show.
    private var nourishStep: NourishStep? {
        NourishStep.shown(
            nourishScorer.step(nourishKey, keypair: keypair),
            pantryHasNoScore: viewModel.pantryHasNoScore,
            hasIngredients: viewModel.recipe?.content.ingredients.isEmpty == false,
            visible: nourishScorer.isVisible(keypair)
        )
    }

    @ViewBuilder
    private var nourishSection: some View {
        switch viewModel.nourishUi {
        case .hidden:
            if let step = nourishStep, let event = viewModel.event {
                NourishScoringSection(step: step) { nourishScorer.score(event, keypair: keypair) }
            }
        case .scored(let score):
            NourishCard(score: score)
        case .authError:
            VStack(alignment: .leading, spacing: 8) {
                Divider()
                Text("Nourish")
                    .font(AppFont.titleMedium)
                    .foregroundStyle(Color.wispOnSurface)
                Text("Something went wrong. Please try again.")
                    .font(AppFont.bodyLarge)
                    .foregroundStyle(Color.wispOnSurfaceVariant)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .accessibilityIdentifier("nourish-auth-error")
        }
    }

    private func commentsSection(_ event: NostrEvent) -> some View {
        RecipeCommentsSection(
            viewModel: comments,
            onWrite: activeUserIsWatchOnly ? nil : { composePresenter?.openReply(parent: event, root: nil) },
            onProfileTap: { path.append(ProfileRoute(pubkey: $0)) },
            onNoteTap: { path.append(ThreadRoute(eventId: $0, authorPubkey: $1)) },
            onHashtagTap: { path.append(HashtagFeedRoute(tag: $0)) },
            onRetry: { Task { await comments.retry() } }
        )
    }

    /// Signed-in: full engagement bar. Watch-only: bookmark only — the
    /// rest of the bar (reply / react / zap) stays gated like `ArticleView`.
    /// The branch is `RecipeEngagementBar.of(watchOnly:)` so the hermetic
    /// gate can pin it without hosting the view.
    @ViewBuilder
    private func engagementBar(_ event: NostrEvent) -> some View {
        switch RecipeEngagementBar.of(watchOnly: activeUserIsWatchOnly) {
        case .bookmarkOnly:
            HStack {
                Spacer()
                RecipeBookmarkButton(event: event, keypair: keypair)
            }
            .padding(.horizontal, 8)
        case .full:
            ArticleActionBar(
                article: event,
                keypair: keypair,
                replyCount: comments.rows.count,
                authorProfile: viewModel.authorProfile,
                zapsOnPosts: ZapGate.postZapVisible(recipientLud16: viewModel.authorProfile?.lud16),
                knownBookmarkTarget: .recipeBookmark
            )
            .padding(.horizontal, 8)
        }
    }

    @ViewBuilder
    private func header(_ recipe: RecipeParser.Recipe, event: NostrEvent) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if let cover = recipe.image, let coverUrl = URL(string: cover) {
                RetryingAsyncImage(
                    url: coverUrl,
                    content: { image in
                        image
                            .resizable()
                            .scaledToFit()
                            .clipShape(RoundedRectangle(cornerRadius: 12))
                    },
                    loading: {
                        RoundedRectangle(cornerRadius: 12)
                            .fill(Color.wispSurfaceVariant.opacity(0.4))
                            .frame(height: 180)
                            .overlay(ProgressView().controlSize(.small))
                    },
                    failure: { EmptyView() }
                )
                // Alt-text handoff: the cover's description rides the event's
                // imeta `alt` slot, matched by exact URL against the `image`
                // tag. Undescribed covers keep the default VoiceOver reading.
                .modifier(AltAccessibilityLabel(
                    label: ContentParser.imetaAltByUrl(event.tags)[cover]
                ))
                .padding(.top, 8)
                Spacer().frame(height: 16)
            }

            Text(recipe.title ?? "Untitled")
                .font(AppFont.titleLarge)
                .foregroundStyle(Color.wispOnSurface)

            if let summary = recipe.summary, !summary.isEmpty {
                Spacer().frame(height: 8)
                Text(summary)
                    .font(AppFont.bodyLarge)
                    .foregroundStyle(Color.wispOnSurfaceVariant)
            }

            Spacer().frame(height: 12)

            Button {
                path.append(ProfileRoute(pubkey: event.pubkey))
            } label: {
                HStack(spacing: 8) {
                    CachedAvatarView(url: viewModel.authorProfile?.picture, size: 32)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(
                            viewModel.authorProfile?.displayString
                                ?? Nip19.shortNpub(hex: event.pubkey)
                        )
                        .font(AppFont.titleMedium)
                        .foregroundStyle(Color.wispOnSurface)
                        Text(ArticleView.formatArticleDate(Int(recipe.publishedAt)))
                            .font(AppFont.bodySmall)
                            .foregroundStyle(Color.wispOnSurfaceVariant)
                    }
                }
            }
            .buttonStyle(.plain)

            if !recipe.categories.isEmpty {
                Spacer().frame(height: 12)
                FlowLayout(spacing: 6) {
                    ForEach(recipe.categories, id: \.self) { category in
                        Button {
                            path.append(RecipeTagFeedRoute(tag: category))
                        } label: {
                            Text(category)
                                .font(.caption.weight(.medium))
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background(
                                    Color.wispSurfaceVariant.opacity(0.6),
                                    in: RoundedRectangle(cornerRadius: 12)
                                )
                                .foregroundStyle(Color.wispPrimary)
                        }
                        .buttonStyle(.plain)
                        .accessibilityHint("Browse \(category) recipes")
                    }
                }
            }

            Spacer().frame(height: 16)
        }
        .padding(.horizontal, 16)
    }

    @ViewBuilder
    private var chips: some View {
        let items: [(String, String)] = [
            viewModel.prepTime.map { ("Prep", $0) },
            viewModel.cookTime.map { ("Cook", $0) },
            viewModel.scaledServings.map { ("Servings", $0) },
        ].compactMap { $0 }

        if !items.isEmpty {
            HStack(spacing: 8) {
                ForEach(items, id: \.0) { label, value in
                    VStack(spacing: 2) {
                        Text(label)
                            .font(AppFont.bodySmall)
                            .foregroundStyle(Color.wispOnSurfaceVariant)
                        Text(value)
                            .font(AppFont.titleMedium)
                            .foregroundStyle(Color.wispOnSurface)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 10)
                    .background(
                        Color.wispSurfaceVariant.opacity(0.45),
                        in: RoundedRectangle(cornerRadius: 10)
                    )
                }
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 16)
        }
    }

    private var scaleRow: some View {
        HStack(spacing: 8) {
            ForEach(RecipeDetailViewModel.scaleOptions, id: \.self) { option in
                let selected = abs(viewModel.scale - option) < 0.001
                Button {
                    viewModel.setScale(option)
                } label: {
                    Text(Self.scaleLabel(option))
                        .font(AppFont.titleMedium)
                        .foregroundStyle(selected ? Color.wispBackground : Color.wispOnSurface)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                        .background(
                            selected ? Color.wispPrimary : Color.wispSurfaceVariant.opacity(0.45),
                            in: RoundedRectangle(cornerRadius: 10)
                        )
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 8)
    }

    private var ingredientsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionTitle("Ingredients")
            ForEach(Array(viewModel.scaledIngredients.enumerated()), id: \.offset) { _, line in
                HStack(alignment: .top, spacing: 8) {
                    Text("•")
                        .foregroundStyle(Color.wispPrimary)
                    Text(line)
                        .font(AppFont.bodyLarge)
                        .foregroundStyle(Color.wispOnSurface)
                }
                .padding(.horizontal, 16)
            }
            Spacer().frame(height: 8)
        }
    }

    private var directionsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionTitle("Directions")
            ForEach(Array((viewModel.recipe?.content.directions ?? []).enumerated()), id: \.offset) { index, step in
                HStack(alignment: .top, spacing: 10) {
                    Text("\(index + 1)")
                        .font(AppFont.titleMedium)
                        .foregroundStyle(Color.wispBackground)
                        .frame(width: 24, height: 24)
                        .background(Color.wispPrimary, in: Circle())
                    Text(step)
                        .font(AppFont.bodyLarge)
                        .foregroundStyle(Color.wispOnSurface)
                }
                .padding(.horizontal, 16)
            }
            Spacer().frame(height: 8)
        }
    }

    private func sectionTitle(_ title: String) -> some View {
        Text(title)
            .font(AppFont.titleMedium)
            .foregroundStyle(Color.wispOnSurface)
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, 4)
    }

    private var canStartCooking: Bool {
        guard let recipe = viewModel.recipe else { return false }
        return !recipe.content.directions.isEmpty
    }

    private var startCookingButton: some View {
        Button(action: startCooking) {
            Label {
                Text("Start cooking")
            } icon: {
                Image("ZapCookingPotFill")
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(width: 20, height: 20)
            }
                .font(AppFont.titleMedium)
                .foregroundStyle(Color.wispBackground)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 14)
                .background(Color.wispPrimary, in: RoundedRectangle(cornerRadius: 12))
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 16)
        .padding(.bottom, 16)
        .accessibilityIdentifier("start-cooking-button")
    }

    private func startCooking() {
        guard let recipe = viewModel.recipe, !recipe.content.directions.isEmpty else { return }
        cookSession = CookModeSession.snapshot(recipe: recipe, scale: viewModel.scale)
        // The kitchen may be offline next time.
        if let id = viewModel.event?.id { Task { await EventStore.shared.keep(id: id) } }
    }

    static func scaleLabel(_ value: Double) -> String {
        switch value {
        case 0.5: return "½×"
        case 1.0: return "1×"
        case 2.0: return "2×"
        case 3.0: return "3×"
        default: return "\(IngredientScaler.formatQuantity(value))×"
        }
    }
}

extension View {
    /// Registers `RecipeRoute` → `RecipeDetailView` on a tab's stack.
    /// Concern 1.5 / 1.6 push this route; 1.3 only registers the destination.
    func recipeNavigation(keypair: Keypair, path: Binding<NavigationPath>) -> some View {
        navigationDestination(for: RecipeRoute.self) { route in
            RecipeDetailView(route: route, keypair: keypair, path: path)
        }
        .navigationDestination(for: RecipeTagFeedRoute.self) { route in
            RecipeTagFeedView(tag: route.tag, keypair: keypair, path: path)
        }
    }
}
