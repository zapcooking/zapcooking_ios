import SwiftUI

/// The Recipes tab. Cookbook-style poster grid, cache-seeded first paint,
/// pull-to-refresh, infinite scroll, curated category chips (Concern 1.7).
///
/// Empty vs loading are different screens: "No recipes yet" only after a
/// load has completed with nothing to show. A slow union shows the skeleton
/// (or the cache-seeded grid), never the empty copy.
struct RecipeFeedView: View {
    let keypair: Keypair
    @Binding var path: NavigationPath
    var onOpenDrawer: () -> Void
    var avatarURL: String?
    /// Sous Chef entry (Concern 2.5). Nil hides the header button — the
    /// host passes nil when `SousChefGate.entryVisible()` is false, so the
    /// kill switch removes the entry point entirely.
    var onSousChef: (() -> Void)?
    /// Cheffy entry (Concern C-E). Same contract: nil when
    /// `CheffyGate.entryVisible()` is false. With both entries present the
    /// atom becomes Android's Intelligence menu (Sous Chef → Cheffy).
    var onCheffy: (() -> Void)?
    /// Gadgets sheet. Android carries the egg timer on this bar as well
    /// as the feed's, so a timer is one tap away from the recipe you are
    /// about to cook.
    var onGadgets: (() -> Void)?
    /// True while the Gadgets sheet is up: the bar draws the filled cut,
    /// mirroring the web header's active weight.
    var gadgetsActive: Bool = false

    @Bindable var viewModel: RecipeFeedViewModel
    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var showMoreTags = false

    /// Recipes | Packs, behind `FeatureFlags.recipePacksEnabled`.
    private enum Section: String, CaseIterable { case recipes = "Recipes", packs = "Packs" }

    private let packsEnabled: Bool
    private let packsEnv: RecipePacksEnvironment
    @State private var section = Section.recipes
    @State private var packs: RecipePacksSession

    init(
        keypair: Keypair,
        path: Binding<NavigationPath>,
        onOpenDrawer: @escaping () -> Void,
        avatarURL: String? = nil,
        onSousChef: (() -> Void)? = nil,
        onCheffy: (() -> Void)? = nil,
        onGadgets: (() -> Void)? = nil,
        gadgetsActive: Bool = false,
        viewModel: RecipeFeedViewModel? = nil,
        packsEnabled: Bool = FeatureFlags.recipePacksEnabled,
        packsEnv: RecipePacksEnvironment? = nil
    ) {
        self.keypair = keypair
        self._path = path
        self.onOpenDrawer = onOpenDrawer
        self.avatarURL = avatarURL
        self.onSousChef = onSousChef
        self.onCheffy = onCheffy
        self.onGadgets = onGadgets
        self.gadgetsActive = gadgetsActive
        self.viewModel = viewModel ?? RecipeFeedViewModel()
        self.packsEnabled = packsEnabled
        let packsEnv = packsEnv ?? .live
        self.packsEnv = packsEnv
        _packs = State(initialValue: RecipePacksSession(env: packsEnv))
    }

    /// Android's Intelligence glyph — the atom, tinted like its siblings in
    /// the bar rather than the web client's purple sparkle.
    private var intelligenceGlyph: some View {
        AtomIcon(size: 24, tint: Color.wispOnSurfaceVariant)
            .frame(width: 44, height: 44)
            .contentShape(Rectangle())
    }

    private var columns: [GridItem] {
        let count = sizeClass == .regular ? 3 : 2
        return Array(repeating: GridItem(.flexible(), spacing: 12), count: count)
    }

    var body: some View {
        sections
            .background(Color.wispBackground)
            .wispTopHeader { header }
            .toolbar(.hidden, for: .navigationBar)
            .task { viewModel.start() }
            .sheet(isPresented: $showMoreTags) {
                allCategoriesSheet
            }
    }

    /// The recipe grid stays in place behind Packs, so it keeps its scroll position.
    @ViewBuilder
    private var sections: some View {
        if packsEnabled {
            ZStack {
                content
                    .opacity(section == .recipes ? 1 : 0)
                    .allowsHitTesting(section == .recipes)
                    .accessibilityHidden(section != .recipes)
                if section == .packs, let model = packs.model, model.pubkey == keypair.pubkey {
                    RecipePacksView(model: model, env: packsEnv)
                }
            }
            .onChange(of: keypair.pubkey, initial: true) { _, pubkey in packs.accountChanged(to: pubkey) }
            .navigationDestination(for: RecipePackRoute.self) { route in
                RecipePackView(route: route, reader: keypair.pubkey, env: packsEnv)
            }
        } else {
            content
        }
    }

    private var sectionSwitch: some View {
        HStack(spacing: 8) {
            ForEach(Section.allCases, id: \.self) { item in
                Button {
                    section = item
                } label: {
                    Text(item.rawValue)
                        .font(PackFont.body.weight(.medium))
                        .lineLimit(1)
                        .minimumScaleFactor(0.6)
                        .foregroundStyle(section == item ? Color.wispBackground : Color.wispOnSurface)
                        .padding(.horizontal, 14)
                        .frame(maxWidth: .infinity, minHeight: 36)
                        .background(
                            section == item ? Color.wispPrimary : Color.wispSurfaceVariant.opacity(0.6), in: Capsule()
                        )
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(section == item ? [.isSelected] : [])
                .accessibilityIdentifier("recipes-section-\(item.rawValue.lowercased())")
            }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                Button(action: onOpenDrawer) {
                    CachedAvatarView(url: avatarURL, size: 32, alwaysLoad: true)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Open menu")

                Text("Recipes")
                    .font(AppFont.titleMedium)
                    .foregroundStyle(Color.wispOnSurface)

                Spacer(minLength: 0)

                // Gadgets then the AI entry, tight against each other —
                // the same trailing group and the same order the feed bar
                // uses, and Android's. Wrapped in a zero-spacing stack so
                // the header's 12 pt does not push them apart.
                HStack(spacing: 0) {
                    if let onGadgets {
                        Button(action: onGadgets) {
                            Image(gadgetsActive ? "ZapNavGadgetsFill" : "ZapNavGadgets")
                                .resizable()
                                .aspectRatio(contentMode: .fit)
                                .frame(height: FeedTopBarLayout.gadgetsGlyphSize)
                                .foregroundStyle(Color.wispOnSurfaceVariant)
                                .frame(width: FeedTopBarLayout.gadgetsTargetSize,
                                       height: FeedTopBarLayout.gadgetsTargetSize)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Gadgets")
                        .accessibilityIdentifier("recipes-gadgets-entry")
                    }

                    // Android's Intelligence menu slot in this top bar: a
                    // menu when both AI tools are on, a direct button when
                    // only one is, nothing when neither.
                    if let onSousChef, let onCheffy {
                        Menu {
                            Button(action: onSousChef) {
                                Label("Sous Chef", systemImage: "sparkles")
                            }
                            .accessibilityIdentifier("sous-chef-entry")
                            Button(action: onCheffy) {
                                Label("Cheffy", systemImage: "bubble.left.and.text.bubble.right")
                            }
                            .accessibilityIdentifier("cheffy-entry")
                        } label: {
                            intelligenceGlyph
                        }
                        .accessibilityLabel("AI tools")
                        .accessibilityIdentifier("intelligence-menu")
                    } else if let onSousChef {
                        Button(action: onSousChef) { intelligenceGlyph }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Sous Chef")
                            .accessibilityIdentifier("sous-chef-entry")
                    } else if let onCheffy {
                        Button(action: onCheffy) { intelligenceGlyph }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Cheffy")
                            .accessibilityIdentifier("cheffy-entry")
                    }
                }
            }
            if packsEnabled { sectionSwitch }
            if section == .recipes { categoryChips }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }

    private var categoryChips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(RecipeTagCatalog.popularRecipeTags, id: \.tag) { tag in
                    NavigationLink(value: RecipeTagFeedRoute(tag: tag.tag)) {
                        RecipeTagChip(tag: tag)
                    }
                    .buttonStyle(.plain)
                }
                Button {
                    showMoreTags = true
                } label: {
                    Text("More ⌄")
                        .font(.caption.weight(.medium))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(
                            Color.wispSurfaceVariant.opacity(0.6),
                            in: Capsule()
                        )
                        .foregroundStyle(Color.wispOnSurface)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("More categories")
            }
        }
    }

    private var allCategoriesSheet: some View {
        NavigationStack {
            ScrollView {
                FlowLayout(spacing: 8) {
                    ForEach(RecipeTagCatalog.recipeTags, id: \.tag) { tag in
                        Button {
                            showMoreTags = false
                            path.append(RecipeTagFeedRoute(tag: tag.tag))
                        } label: {
                            RecipeTagChip(tag: tag)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(16)
            }
            .background(Color.wispBackground)
            .navigationTitle("All categories")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { showMoreTags = false }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    @ViewBuilder
    private var content: some View {
        if viewModel.isAwaitingFirstPaint {
            loadingGrid
        } else if viewModel.isEmpty {
            emptyState
        } else {
            recipeGrid
        }
    }

    /// Skeleton tiles — "still fetching", never the empty copy.
    private var loadingGrid: some View {
        ScrollView {
            LazyVGrid(columns: columns, spacing: 12) {
                ForEach(0..<12, id: \.self) { _ in
                    RecipePosterSkeleton()
                        .aspectRatio(2.0 / 3.0, contentMode: .fit)
                }
            }
            .padding(16)
        }
        .disabled(true)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Fetching recipes")
    }

    private var emptyState: some View {
        VStack(spacing: 8) {
            Spacer()
            Text("🍳")
                .font(.system(size: 40))
            Text("No recipes yet")
                .font(AppFont.bodyLarge)
                .foregroundStyle(Color.wispOnSurfaceVariant)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .refreshable { await viewModel.refresh() }
    }

    private var recipeGrid: some View {
        ScrollView {
            LazyVGrid(columns: columns, spacing: 12) {
                ForEach(Array(viewModel.events.enumerated()), id: \.element.id) { index, event in
                    RecipeCardView(event: event)
                        .onAppear {
                            viewModel.loadMoreIfNeeded(
                                currentIndex: index,
                                total: viewModel.events.count
                            )
                        }
                }
                if viewModel.isLoading {
                    RecipePosterSkeleton()
                        .aspectRatio(2.0 / 3.0, contentMode: .fit)
                        .gridCellColumns(columns.count)
                        .frame(maxWidth: 150)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                }
            }
            .padding(16)
        }
        .ignoresSafeArea(.keyboard, edges: .bottom)
        .refreshable { await viewModel.refresh() }
    }
}
