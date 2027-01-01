import SwiftUI

/// The My Kitchen hub behind `BottomTab.kitchen` (Concern 3.2 / 3.5).
///
/// Android (`RecipeFeedScreen.kt` COOKBOOK segment) has five sub-tabs in
/// order Saved · Published · Grocery · Planner · Nourish. iOS has no Grocery
/// yet and keeps Android's relative order for the rest. Nourish is an entry
/// card into Explore (Concern 3.5), hidden when `nourishEnabled` is off.
/// Planner is hidden when `mealPlannerEnabled` is off, and for watch-only
/// accounts, which can't unlock a plan.
///
/// The selected section is plain `@State`: this view stays mounted at the
/// kitchen stack's root, so the selection survives pushing a recipe and
/// coming back (Android's `rememberSaveable` parity).
enum MyKitchenSection: String, CaseIterable, Identifiable {
    case saved
    case published
    case planner
    case nourish

    var id: String { rawValue }

    var title: String {
        switch self {
        case .saved: "Saved"
        case .published: "Published"
        case .planner: "Planner"
        case .nourish: "Nourish"
        }
    }

    static func visibleCases(
        nourishEnabled: Bool = FeatureFlags.nourishEnabled,
        plannerEnabled: Bool = FeatureFlags.mealPlannerEnabled,
        isWatchOnly: Bool = false
    ) -> [MyKitchenSection] {
        allCases.filter { section in
            switch section {
            case .saved, .published: true
            case .planner: plannerEnabled && !isWatchOnly
            case .nourish: nourishEnabled
            }
        }
    }
}

struct MyKitchenView: View {
    let keypair: Keypair
    @Binding var path: NavigationPath
    var onOpenDrawer: () -> Void
    var avatarURL: String?
    var onBrowseRecipes: () -> Void = {}
    var onCreateRecipe: () -> Void = {}

    @State private var selected: MyKitchenSection = .saved

    private var sections: [MyKitchenSection] {
        MyKitchenSection.visibleCases(isWatchOnly: keypair.isWatchOnly)
    }

    /// Saved when the selected section isn't there, such as Planner after
    /// switching to a watch-only account.
    private var section: MyKitchenSection { sections.contains(selected) ? selected : .saved }

    var body: some View {
        content
            .background(Color.wispBackground)
            .wispTopHeader { header }
            .toolbar(.hidden, for: .navigationBar)
            .navigationDestination(for: RecipeCollectionRoute.self) { route in
                RecipeCollectionDetailView(route: route)
            }
            .navigationDestination(for: NourishExploreRoute.self) { _ in
                NourishExploreView()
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

                Text("My Kitchen")
                    .font(AppFont.titleMedium)
                    .foregroundStyle(Color.wispOnSurface)

                Spacer(minLength: 0)
            }
            sectionTabs
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }

    private var sectionTabs: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(sections) { tab in
                    let isSelected = section == tab
                    Button {
                        selected = tab
                    } label: {
                        Text(tab.title)
                            .font(.caption.weight(.medium))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(
                                isSelected ? Color.wispPrimary : Color.wispSurfaceVariant.opacity(0.6),
                                in: Capsule()
                            )
                            .foregroundStyle(isSelected ? Color.wispBackground : Color.wispOnSurface)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(tab.title)
                    .accessibilityAddTraits(isSelected ? [.isSelected] : [])
                    .accessibilityIdentifier("kitchen-tab-\(tab.rawValue)")
                }
            }
        }
    }

    @ViewBuilder
    private var content: some View {
        switch section {
        case .saved:
            SavedRecipesView(keypair: keypair, path: $path)
        case .published:
            PublishedRecipesView(keypair: keypair)
        case .planner:
            PlannerSection(
                keypair: keypair, onBrowseRecipes: onBrowseRecipes, onCreateRecipe: onCreateRecipe,
                isCovered: !path.isEmpty, onOpenRecipe: { path.append($0) }
            )
        case .nourish:
            NourishPlaceholderView(path: $path)
        }
    }
}
