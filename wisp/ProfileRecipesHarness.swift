#if DEBUG
import SwiftUI
import UIKit

/// Debug-only host for the real `ProfileView`, reached with
/// `-ProfileRecipesHarness <scenario>` — the screenshot path for the profile
/// Recipes tab. No login: the profile and the recipes are seeded here.
///
/// The recipes go in through `RecipeRepository.shared.profileSession(for:)`,
/// the same session `ProfileViewModel` asks for when the tab opens, so the
/// grid on screen came through the repository's reduction rather than around
/// it. This harness keeps the session alive until the view model takes it.
///
/// Unlike the card harnesses this one is not offline: `ProfileView` and the
/// session both query relays for the made-up pubkey and get nothing back.
/// The empty scenarios show their line once that query has finished.
struct ProfileRecipesHarness: View {
    enum Scenario: String {
        /// My own profile, with recipes.
        case own
        /// Someone else's profile, with recipes.
        case other
        /// My own profile, nothing published.
        case ownEmpty
        /// Someone else's profile, nothing published.
        case otherEmpty
        /// Someone else's profile, a member.
        case member
        /// The same, with a long name.
        case memberLongName
        /// A member who follows you.
        case memberFollowsYou
        /// A long name with a custom emoji, and "Follows you".
        case memberEmojiName
        /// My own profile, a Founder.
        case founder
        /// Someone else's profile, on the purple tier.
        case proKitchen
        /// A member's profile outside the US: no hat.
        case memberAbroad
        /// A member's profile before the country is known, with buttons to
        /// change it.
        case memberCountryChanges
    }

    static let me = String(repeating: "5e", count: 32)
    static let chef = String(repeating: "c4", count: 32)

    private static let breadURL = "https://harness.invalid/bread.png"

    static let titles = [
        "Weeknight Sourdough", "Tuscan Peposo", "Shakshuka", "Charred Corn Salad",
        "Miso Butter Noodles", "Lemon Olive Oil Cake",
    ]

    /// The storefront, fed by hand. Replaces the App Store's answer.
    private static let countries = AsyncStream<String?>.makeStream()
    private static var watchesCountry = false

    private let pubkey: String
    private let showsCountryButtons: Bool
    @State private var session: RecipeAuthorSession
    @Environment(\.colorScheme) private var systemColorScheme
    @Environment(\.colorSchemeContrast) private var contrast

    init(scenario: Scenario) {
        let own = [.own, .ownEmpty, .founder].contains(scenario)
        let pubkey = own ? Self.me : Self.chef
        self.pubkey = pubkey

        let chefName = switch scenario {
        case .memberLongName: "Nonna Giuseppina of the Sunday Sauce and the Sourdough Bread"
        case .memberEmojiName: "Nonna :bread: Giuseppina of the Sunday Sauce and the Sourdough Bread"
        default: "Nonna"
        }
        EmojiImageCache.shared.seed(Self.poster(.systemBrown), for: Self.breadURL)
        ProfileViewModel.harnessFollowsYou = [.memberFollowsYou, .memberEmojiName].contains(scenario)
        Self.seedProfile(pubkey: Self.me, json: #"{"name":"seth","display_name":"Seth","about":"Cooking, mostly on weeknights."}"#)
        Self.seedProfile(pubkey: Self.chef, json: #"{"name":"nonna","display_name":"\#(chefName)","about":"Sunday sauce and the bread to go with it."}"#)

        showsCountryButtons = scenario == .memberCountryChanges
        if !Self.watchesCountry {
            Self.watchesCountry = true
            let country: String? = switch scenario {
            case .memberAbroad: "GBR"
            case .memberCountryChanges: nil
            default: CookPlusRegion.usCountryCode
            }
            CookPlusRegion.shared.watch(current: { country }, updates: Self.countries.stream)
        }

        // The lookup runs as in the app, but no scenario asks the server.
        let tier: String? = switch scenario {
        case .member, .memberLongName, .memberFollowsYou, .memberEmojiName, .memberAbroad, .memberCountryChanges: "standard"
        case .founder: "founders"
        case .proKitchen: "pro_kitchen"
        case .own, .other, .ownEmpty, .otherEmpty: nil
        }
        MemberBadges.shared.useHarnessAnswer(MemberBadgeAnswer(active: tier != nil, tier: tier))

        let session = RecipeRepository.shared.profileSession(for: pubkey)
        if scenario == .own || scenario == .other {
            session.ingest(Self.recipes(author: pubkey))
        }
        _session = State(initialValue: session)
    }

    var body: some View {
        // Light and dark, as `RootContainer` sets them in the app.
        let resolved = AppSettings.shared.resolveTheme(systemColorScheme: systemColorScheme, contrast: contrast)
        ResolvedThemeProxy.update(resolved)
        return NavigationStack {
            ProfileView(pubkey: pubkey, activeUserPubkey: Self.me)
                .navigationDestination(for: RecipeRoute.self) { route in
                    Text("Opened recipe reader: \(route.dTag)")
                        .foregroundStyle(Color.wispOnSurface)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(Color.wispBackground)
                        .accessibilityIdentifier("opened-route")
                }
        }
        .overlay(alignment: .bottom) {
            if showsCountryButtons {
                HStack {
                    Button("Country: USA") { Self.countries.continuation.yield(CookPlusRegion.usCountryCode) }
                    Button("Country: GBR") { Self.countries.continuation.yield("GBR") }
                }
                .buttonStyle(.borderedProminent)
                .padding(.bottom, 40)
            }
        }
        .environment(\.theme, resolved)
        .id(systemColorScheme)
    }

    private static func recipes(author: String) -> [NostrEvent] {
        let colors: [UIColor] = [.systemOrange, .systemBrown, .systemRed, .systemYellow, .systemTeal, .systemPink]
        return zip(titles, colors).enumerated().map { index, pair in
            let (title, color) = pair
            let dTag = title.lowercased().replacingOccurrences(of: " ", with: "-")
            let url = "https://harness.invalid/profile-\(dTag).jpg"
            if let parsed = URL(string: url) {
                DecodedImageCache.storeStatic(
                    poster(color),
                    for: InlineMediaLoader.staticKey(url: parsed, maxPixelSize: nil)
                )
            }
            return NostrEvent(
                id: String(format: "%064x", index + 1),
                pubkey: author,
                kind: RecipeParser.recipeKind,
                createdAt: 1_760_000_000 - index * 86_400,
                tags: [["d", dTag], ["title", title], ["image", url], ["t", "zapcooking"]],
                content: "## Ingredients\n\n- flour\n- water\n\n## Directions\n\n1. Mix.\n2. Bake.",
                sig: ""
            )
        }
    }

    /// A 2:3 poster stand-in: a flat colour with a diagonal.
    private static func poster(_ color: UIColor) -> UIImage {
        let size = CGSize(width: 400, height: 600)
        return UIGraphicsImageRenderer(size: size).image { context in
            color.setFill()
            context.fill(CGRect(origin: .zero, size: size))
            UIColor.white.withAlphaComponent(0.4).setStroke()
            let line = UIBezierPath()
            line.move(to: .zero)
            line.addLine(to: CGPoint(x: size.width, y: size.height))
            line.lineWidth = 10
            line.stroke()
        }
    }

    private static func seedProfile(pubkey: String, json: String) {
        ProfileRepository.shared.updateFromEvent(NostrEvent(
            id: "harness-profile-recipes-kind0-\(pubkey.prefix(8))", pubkey: pubkey, kind: 0,
            createdAt: Int(Date().timeIntervalSince1970), tags: [["emoji", "bread", breadURL]],
            content: json, sig: ""
        ))
    }
}
#endif
