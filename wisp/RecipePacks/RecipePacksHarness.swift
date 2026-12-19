#if DEBUG
import SwiftUI
import UIKit

/// Debug-only host for the real Recipes tab with packs on, reached with
/// `-RecipePacksHarness <scenario>`. No login and no network: the relays, people,
/// packs and photos are made up here. The reading, checking and screens are the real
/// thing.
struct RecipePacksHarness: View {
    enum Scenario: String {
        case packs, none, failed, off
    }

    private let scenario: Scenario
    private let env: RecipePacksEnvironment
    @State private var feed: RecipeFeedViewModel
    @State private var path = NavigationPath()
    @State private var relays: HarnessRelays
    @Environment(\.colorScheme) private var systemColorScheme
    @Environment(\.colorSchemeContrast) private var contrast

    init(scenario: Scenario) {
        self.scenario = scenario
        let relays = HarnessRelays(scenario: scenario)
        _relays = State(initialValue: relays)
        env = relays.environment
        let repository = RecipeRepository(relays: [])
        repository.ingest(PackFixtures.feed)
        _feed = State(initialValue: RecipeFeedViewModel(repository: repository))
    }

    var body: some View {
        let settings = AppSettings.shared
        let resolved = settings.resolveTheme(systemColorScheme: systemColorScheme, contrast: contrast)
        ResolvedThemeProxy.update(resolved)
        return NavigationStack(path: $path) {
            RecipeFeedView(
                keypair: Keypair(privkey: "", pubkey: PackFixtures.reader.pubkey), path: $path, onOpenDrawer: {},
                viewModel: feed, packsEnabled: scenario != .off, packsEnv: env
            )
            .navigationDestination(for: RecipeRoute.self) { route in
                Text("Opened \(route.dTag)").accessibilityIdentifier("opened-recipe")
            }
        }
        .overlay(alignment: .bottomLeading) {
            // For the UI test: how many requests were sent.
            Text("requests \(relays.requests)").font(.system(size: 1)).opacity(0.02)
                .accessibilityIdentifier("harness-requests")
        }
        .background(Color.wispBackground)
        .environment(settings)
        .environment(\.theme, resolved)
        .preferredColorScheme(settings.preferredColorScheme)
    }
}

@Observable
@MainActor
private final class HarnessRelays {
    private(set) var requests = 0
    @ObservationIgnored private let scenario: RecipePacksHarness.Scenario

    init(scenario: RecipePacksHarness.Scenario) { self.scenario = scenario }

    /// Refuse, so that one missing recipe can't be told from one that isn't there.
    private static let refusing: Set<String> = ["wss://nos.lol", "wss://eden.nostr.land", "wss://relay.noswhere.com"]

    var environment: RecipePacksEnvironment {
        RecipePacksEnvironment(
            reader: RelayReader(
                transport: RelayReadTransport(
                    subscribe: { [self] _, urls, filters, sink in
                        requests += 1
                        let asksForRecipes = filters.contains { $0.kinds == [RecipeParser.recipeKind] }
                        for url in urls {
                            if scenario == .failed || (asksForRecipes && Self.refusing.contains(url)) {
                                sink.onClosed(url, "blocked: harness")
                                continue
                            }
                            if scenario == .packs {
                                for event in PackFixtures.published where filters.contains(where: { Self.matches(event, $0) }) {
                                    sink.onEvent(event, url)
                                }
                            }
                            sink.onEose(url)
                        }
                    },
                    connected: { _ in Set(RecipePackLoader.relays.own) },
                    unsubscribe: { _ in }
                ),
                clock: .live
            ),
            writeRelays: { $0 == PackFixtures.unreachable.pubkey ? .failed : .noList },
            storedPacks: { [] },
            storedList: { _ in nil },
            storedRecipes: { [] },
            keep: { _ in },
            visibility: .live,
            profiles: { _ in PackFixtures.profiles }
        )
    }

    private static func matches(_ event: NostrEvent, _ filter: NostrFilter) -> Bool {
        func has(_ name: String, _ values: [String]?) -> Bool {
            values.map { values in event.tags.contains { $0.count > 1 && $0[0] == name && values.contains($0[1]) } } ?? true
        }
        return filter.kinds?.contains(event.kind) ?? true && filter.authors?.contains(event.pubkey) ?? true
            && has("d", filter.dTags) && has("t", filter.tTags)
    }
}

@MainActor
private enum PackFixtures {
    /// Made-up people with fixed keys, so every run looks the same.
    struct Person {
        let key: Data
        let pubkey: String

        init(_ seed: UInt8) {
            key = Data(repeating: seed, count: 32)
            pubkey = (try? Schnorr.xonlyPubkey(privkey32: key)).map(Hex.encode) ?? ""
        }

        func sign(_ kind: Int, _ tags: [[String]], _ age: Int, _ content: String = "") -> NostrEvent? {
            try? NostrEvent.sign(
                privkey32: key, pubkey: pubkey, kind: kind, createdAt: 1_766_000_000 - age, tags: tags, content: content
            )
        }

        func pack(_ id: String, _ title: String, _ summary: String, photo: UIColor?, _ recipes: [String], age: Int) -> NostrEvent? {
            var tags = [["d", id], ["title", title], ["description", summary], ["t", "recipe-pack"], ["t", "zap-cooking"]]
            if let photo { tags.append(["image", PackFixtures.photo("pack-\(id)", photo, RecipePackCover.pixels)]) }
            return sign(RecipeAddress.packKind, tags + recipes.map { ["a", $0] }, age)
        }

        func address(_ id: String) -> String { "30023:\(pubkey):\(id)" }
    }

    static let reader = Person(1), ann = Person(2), ben = Person(3), unreachable = Person(4)

    static let profiles: [String: ProfileData] = [
        ann.pubkey: ProfileData(pubkey: ann.pubkey, json: ["name": "Ann Baker"]),
        ben.pubkey: ProfileData(pubkey: ben.pubkey, json: ["name": "Ben Cook"]),
        reader.pubkey: ProfileData(pubkey: reader.pubkey, json: ["name": "Me"]),
    ]

    private static let dishes: [(String, UIColor)] = [
        ("Shakshuka", .systemOrange), ("Tuscan Peposo", .systemBrown), ("Miso Butter Noodles", .systemYellow),
        ("Charred Corn Salad", .systemGreen), ("Lemon Olive Oil Cake", .systemTeal),
        ("Slow-Roasted Tomato and Fennel Soup", .systemRed),
    ]

    private static func recipe(_ id: String, _ title: String, _ color: UIColor, age: Int) -> NostrEvent? {
        ann.sign(
            RecipeParser.recipeKind,
            [["d", id], ["title", title], ["image", photo("recipe-\(id)", color, nil)], ["t", "zapcooking"]], age,
            "## Ingredients\n\n- flour\n\n## Directions\n\n1. Mix."
        )
    }

    /// Enough recipes to scroll. Not in any pack.
    static let feed: [NostrEvent] = (0..<40).compactMap { index in
        let dish = dishes[index % dishes.count]
        return recipe("feed-\(index)", "\(dish.0) \(index + 1)", dish.1, age: index)
    }

    static let published: [NostrEvent] = {
        let ids = dishes.indices.map { "dish-\($0)" }
        let all = ids.map(ann.address)
        let recipes = dishes.enumerated().map { recipe("dish-\($0)", $1.0, $1.1, age: 1000) }
        let gone = ann.sign(RecipeParser.recipeKind, [["d", "gone"], ["deleted", "true"]], 500)
        return (recipes + [
            gone,
            ann.pack("weeknight", "Weeknight Dinners", "Six dinners that are on the table in under an hour.",
                     photo: .systemOrange, all, age: 10),
            ben.pack("picnic", "A Long Summer Picnic by the Lake, With Cake for Everyone",
                     "Food that travels well and tastes good warm or cold.",
                     photo: .systemGreen, [all[3], all[4], ann.address("gone"), all[0], ann.address("lost")], age: 20),
            ben.pack("one-pot", "One Pot", "", photo: nil, [all[1]], age: 30),
            reader.pack("my-recipes", "My Recipes", "What I cook most.", photo: .systemTeal, Array(all.prefix(3)), age: 40),
            reader.sign(RecipePackLoader.savedListKind, [
                ["d", RecipePackLoader.savedListDTag], ["a", "30004:\(ann.pubkey):weeknight"],
                ["a", "30004:\(ben.pubkey):deleted"], ["a", "30004:\(unreachable.pubkey):somewhere"],
            ], 0),
        ]).compactMap { $0 }
    }()

    /// Draws a photo, and puts it where the image loader looks first.
    static func photo(_ name: String, _ color: UIColor, _ pixels: CGFloat?) -> String {
        let url = "https://harness.invalid/\(name).jpg"
        let size = CGSize(width: 480, height: 300)
        let image = UIGraphicsImageRenderer(size: size).image { context in
            color.setFill()
            context.fill(CGRect(origin: .zero, size: size))
            UIColor.white.withAlphaComponent(0.5).setFill()
            context.cgContext.fillEllipse(in: CGRect(x: 140, y: 50, width: 200, height: 200))
        }
        if let parsed = URL(string: url) {
            DecodedImageCache.storeStatic(image, for: InlineMediaLoader.staticKey(url: parsed, maxPixelSize: pixels))
        }
        return url
    }
}
#endif
