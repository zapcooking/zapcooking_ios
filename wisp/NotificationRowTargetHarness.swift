#if DEBUG
import SwiftUI

/// Debug-only host for one expanded `NotificationRowView` whose target is
/// the user's own recipe, reached with `-NotificationRowTargetHarness
/// <scenario>` — the same pattern as `-NotificationRowHarness` and
/// `-RecipeGridHarness`. It shows what the row puts under itself and, since
/// the row sits in a `NavigationStack`, which route a tap on that pushes.
///
/// No login and no network: the recipe is seeded into `ArticleCache` (the
/// coordinate lookup) and `QuotedNoteCache` (the id lookup), the foreign note
/// into `QuotedNoteCache`, and each destination is a label naming the route
/// rather than the real screen.
struct NotificationRowTargetHarness: View {
    enum Scenario: String {
        /// A repost that names my recipe's coordinate and no event id.
        case coordinateOnly
        /// A reaction that names my recipe's coordinate, and beside it an
        /// event id that is not mine — here, someone else's note.
        case coordinateWithForeignId
        /// A reaction on my recipe by event id alone; the id is one of mine.
        case recipeById
    }

    static let recipeDTag = "harness-sourdough"
    static let foreignNoteText = "Not your recipe. A stranger's note."

    @State private var viewModel: NotificationsViewModel
    private let item: FlatNotificationItem

    init(scenario: Scenario) {
        let account = Self.randomKeypair()
        let actor = Self.randomKeypair()
        let stranger = Self.randomKeypair()
        let vm = NotificationsViewModel(keypair: account)

        let recipe = Self.makeRecipe(author: account.pubkey)
        let foreignNote = NostrEvent(
            id: String(repeating: "f", count: 64), pubkey: stranger.pubkey, kind: 1,
            createdAt: Int(Date().timeIntervalSince1970) - 3600,
            tags: [], content: Self.foreignNoteText, sig: ""
        )
        ArticleCache.shared.store(recipe)
        QuotedNoteCache.shared.cache(recipe)
        QuotedNoteCache.shared.cache(foreignNote)
        Self.seedProfile(pubkey: account.pubkey, json: #"{"name":"me","display_name":"Me"}"#)
        Self.seedProfile(pubkey: actor.pubkey, json: #"{"name":"amelia","display_name":"Amelia"}"#)
        Self.seedProfile(pubkey: stranger.pubkey, json: #"{"name":"stranger","display_name":"Stranger"}"#)

        let coordinate = "30023:\(account.pubkey):\(Self.recipeDTag)"
        let now = Int(Date().timeIntervalSince1970)
        var item: FlatNotificationItem
        switch scenario {
        case .coordinateOnly:
            item = FlatNotificationItem(id: "harness-target-repost", kind: .repost,
                                        actorPubkey: actor.pubkey, referencedEventId: "",
                                        timestamp: now - 5 * 60)
            item.referencedCoordinate = coordinate
        case .coordinateWithForeignId:
            item = FlatNotificationItem(id: "harness-target-reaction", kind: .reaction,
                                        actorPubkey: actor.pubkey, referencedEventId: foreignNote.id,
                                        timestamp: now - 5 * 60, emoji: "❤")
            item.referencedCoordinate = coordinate
        case .recipeById:
            NotificationRepository.shared.selfEventIds = [recipe.id]
            item = FlatNotificationItem(id: "harness-target-by-id", kind: .reaction,
                                        actorPubkey: actor.pubkey, referencedEventId: recipe.id,
                                        timestamp: now - 5 * 60, emoji: "❤")
        }
        // Open in either persisted list style: not folded shut under
        // `.expanded`, and the accordion's one open row under `.compact`.
        vm.collapsedItemIds = []
        vm.expandedItemId = item.id
        _viewModel = State(initialValue: vm)
        self.item = item
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 0) {
                    NotificationRowView(
                        item: item,
                        viewModel: viewModel,
                        onPeerTap: { _ in },
                        onDmTap: { _ in },
                        onNoteTap: { id, _ in openedThread = id }
                    )
                    Divider().overlay(Color.wispSurfaceVariant.opacity(0.4))
                }
            }
            .background(Color.wispBackground)
            .toolbar(.hidden, for: .navigationBar)
            .navigationDestination(for: RecipeRoute.self) { route in
                opened("Opened recipe reader: \(route.dTag)")
            }
            .navigationDestination(for: ArticleRoute.self) { route in
                opened("Opened article reader: \(route.dTag)")
            }
            .navigationDestination(item: $openedThread) { id in
                opened("Opened note thread: \(id.prefix(8))")
            }
        }
    }

    /// Set by the row's `onNoteTap`, which in the app pushes a `ThreadRoute`.
    @State private var openedThread: String?

    private func opened(_ text: String) -> some View {
        Text(text)
            .foregroundStyle(Color.wispOnSurface)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color.wispBackground)
            .accessibilityIdentifier("opened-route")
    }

    private static func makeRecipe(author: String) -> NostrEvent {
        NostrEvent(
            id: String(repeating: "c", count: 64), pubkey: author, kind: 30023,
            createdAt: Int(Date().timeIntervalSince1970) - 86400,
            tags: [
                ["d", recipeDTag],
                ["title", "Weeknight Sourdough"],
                ["summary", "The current version of the recipe, opened from its coordinate."],
                ["t", "zapcooking"],
            ],
            content: "## Chef's notes\n\nA loaf for a weeknight.\n\n## Ingredients\n\n- flour\n- water\n\n## Directions\n\n1. Mix.\n2. Bake.",
            sig: ""
        )
    }

    private static func randomKeypair() -> Keypair {
        let priv = Schnorr.randomPrivkey()
        let pub = (try? Schnorr.xonlyPubkey(privkey32: priv)) ?? Data(count: 32)
        return Keypair(privkey: Hex.encode(priv), pubkey: Hex.encode(pub))
    }

    private static func seedProfile(pubkey: String, json: String) {
        ProfileRepository.shared.updateFromEvent(NostrEvent(
            id: "harness-target-kind0-\(pubkey.prefix(8))", pubkey: pubkey, kind: 0,
            createdAt: Int(Date().timeIntervalSince1970), tags: [], content: json, sig: ""
        ))
    }
}
#endif
