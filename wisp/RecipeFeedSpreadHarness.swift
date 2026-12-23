#if DEBUG
import SwiftUI

/// Debug-only host for the real Recipes tab over a made-up catalog, reached with
/// `-RecipeFeedSpreadHarness <scenario>`. No login and no network: the pages come
/// from here. One author, "Archive", fills the newest pages.
struct RecipeFeedSpreadHarness: View {
    enum Scenario: String {
        /// Archive has the newest 110 recipes and more further down.
        case archive
        /// Twelve cooks taking turns.
        case mixed
        /// Nine recipes in all, seven by Archive.
        case small
        /// Recipe 250 and older are stored. The pages between wait for "Answer".
        case gap
    }

    @State private var feed: RecipeFeedViewModel
    @State private var path = NavigationPath()
    @State private var catalog: Catalog
    @Environment(\.colorScheme) private var systemColorScheme
    @Environment(\.colorSchemeContrast) private var contrast

    init(scenario: Scenario) {
        let catalog = Catalog(scenario)
        _catalog = State(initialValue: catalog)
        _feed = State(initialValue: RecipeFeedViewModel(repository: RecipeRepository(
            relays: [], isMuted: { _ in false }, isReported: { _ in false },
            seedCache: { catalog.stored }, fetchFeed: { await catalog.page($0) }
        )))
    }

    var body: some View {
        let settings = AppSettings.shared
        let resolved = settings.resolveTheme(systemColorScheme: systemColorScheme, contrast: contrast)
        ResolvedThemeProxy.update(resolved)
        return NavigationStack(path: $path) {
            RecipeFeedView(
                keypair: Keypair(privkey: "", pubkey: String(repeating: "1", count: 64)), path: $path,
                onOpenDrawer: {}, viewModel: feed, packsEnabled: false
            )
            .navigationDestination(for: RecipeRoute.self) { route in
                Text("Opened \(route.dTag)").accessibilityIdentifier("opened-recipe")
            }
        }
        .overlay(alignment: .bottomLeading) {
            // For the UI test: pages asked for, and the order of every card.
            VStack {
                Text("\(catalog.pages)").accessibilityIdentifier("harness-pages")
                Text(feed.events.map { $0.pubkey == Catalog.archive ? "A" : "c" }.joined())
                    .accessibilityIdentifier("harness-order")
            }
            .font(.system(size: 1)).opacity(0.02)
        }
        .overlay(alignment: .bottomTrailing) {
            if catalog.isWaiting {
                Button("Answer") { catalog.isWaiting = false }
                    .padding(8).background(.thinMaterial).accessibilityIdentifier("harness-answer")
            }
        }
        .background(Color.wispBackground)
        .environment(settings)
        .environment(\.theme, resolved)
        .preferredColorScheme(settings.preferredColorScheme)
    }

    @Observable
    @MainActor
    fileprivate final class Catalog {
        static let archive = String(repeating: "a", count: 64)
        private(set) var pages = 0
        var isWaiting = false
        @ObservationIgnored private let events: [NostrEvent]
        @ObservationIgnored private(set) var stored: [NostrEvent] = []

        init(_ scenario: Scenario) {
            let count: Int, isArchive: (Int) -> Bool
            switch scenario {
            case .archive: (count, isArchive) = (400, { $0 < 110 || $0 % 3 == 0 })
            case .mixed: (count, isArchive) = (200, { $0 % 12 == 0 })
            case .small: (count, isArchive) = (9, { $0 < 7 })
            case .gap: (count, isArchive) = (400, { $0 < 250 && $0 % 5 != 0 })
            }
            events = (0..<count).map { index in
                let cook = index % 12 + 1
                let byArchive = isArchive(index)
                return NostrEvent(
                    id: String(format: "%064x", index + 1),
                    pubkey: byArchive ? Self.archive : String(format: "%064x", cook),
                    kind: RecipeParser.recipeKind,
                    createdAt: 1_766_000_000 - index,
                    tags: [["d", "r\(index)"], ["t", "zapcooking"],
                           ["title", byArchive ? "Archive recipe \(index)" : "Cook \(cook) recipe \(index)"]],
                    content: "## Ingredients\n\n- flour\n\n## Directions\n\n1. Mix.",
                    sig: ""
                )
            }
            if scenario == .gap {
                stored = Array(events[250...])
                isWaiting = true
            }
        }

        func page(_ filter: NostrFilter) async -> [NostrEvent] {
            pages += 1
            try? await Task.sleep(for: .milliseconds(300))
            while filter.until != nil, isWaiting, !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(50))
            }
            return Array(events.filter { $0.createdAt <= filter.until ?? Int.max }.prefix(filter.limit ?? 50))
        }
    }
}
#endif
